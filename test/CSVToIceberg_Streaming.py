from pyspark.sql import SparkSession, functions as F
import math
import sys

BASE_PATH = "s3a://rdd/data/"
FILES = [
    "job_skills.csv",
    "job_summary.csv",
    "linkedin_job_postings.csv",
]

TARGET_PARTITION_SIZE_MB = 128
TARGET_PARTITION_BYTES = TARGET_PARTITION_SIZE_MB * 1024 * 1024


def get_total_size_bytes(spark, file_path):
    """Return total size in bytes for the given path using Hadoop FS APIs."""
    jvm = spark._jvm  # pylint: disable=protected-access
    hadoop_conf = spark._jsc.hadoopConfiguration()  # pylint: disable=protected-access
    path_obj = jvm.org.apache.hadoop.fs.Path(file_path)
    fs = path_obj.getFileSystem(hadoop_conf)
    content_summary = fs.getContentSummary(path_obj)
    return content_summary.getLength()


def main():
    try:
        print("[START] Creating Spark session...", file=sys.stderr)

        spark = (
            SparkSession.builder
            .appName("CSV-Parallel-2Workers-Fixed")
            .config("spark.executor.instances", "2")
            .config("spark.executor.cores", "4")
            .config("spark.executor.memory", "4g")
            .config("spark.dynamicAllocation.enabled", "false")
            .getOrCreate()
        )

        print("[INFO] Spark session created successfully", file=sys.stderr)

        sc = spark.sparkContext
        default_parallelism = sc.defaultParallelism
        print(f"[INFO] Default parallelism: {default_parallelism}", file=sys.stderr)

        # Align shuffle parallelism with total executor cores to use both workers.
        spark.conf.set("spark.sql.shuffle.partitions", default_parallelism)

        print("[TEST] Testing simple DataFrame...", file=sys.stderr)
        test_df = spark.range(0, 100, 1, default_parallelism)
        test_count = test_df.count()
        print(f"[TEST] Count successful: {test_count}", file=sys.stderr)

        for file_name in FILES:
            try:
                file_path = BASE_PATH + file_name
                print(f"\n[PROCESSING] {file_name}", file=sys.stderr)

                df = spark.read.option("header", "true").csv(file_path)
                df = df.withColumn("_source", F.lit(file_name))

                initial_partitions = df.rdd.getNumPartitions()
                print(f"  Initial partitions: {initial_partitions}", file=sys.stderr)

                try:
                    total_size_bytes = get_total_size_bytes(spark, file_path)
                    total_size_mb = total_size_bytes / (1024 * 1024)
                    size_based_partitions = max(
                        1, math.ceil(total_size_bytes / TARGET_PARTITION_BYTES)
                    )
                    target_partitions = max(default_parallelism, size_based_partitions)
                    print(f"  File size: {total_size_mb:.2f} MB", file=sys.stderr)
                    print(
                        f"  Target partitions (~{TARGET_PARTITION_SIZE_MB} MB each): {target_partitions}",
                        file=sys.stderr,
                    )
                except Exception as size_error:  # pylint: disable=broad-except
                    target_partitions = max(default_parallelism, initial_partitions)
                    print(f"  [WARN] Could not determine file size: {size_error}", file=sys.stderr)
                    print("  Falling back to default parallelism.", file=sys.stderr)

                df_repartitioned = (
                    df if target_partitions == initial_partitions else df.repartition(target_partitions)
                )

                final_partitions = df_repartitioned.rdd.getNumPartitions()
                print(f"  Final partitions: {final_partitions}", file=sys.stderr)

                row_count = df_repartitioned.count()
                print(f"  Row count: {row_count}", file=sys.stderr)

                partition_counts = (
                    df_repartitioned.rdd
                    .mapPartitionsWithIndex(lambda idx, iterator: [(idx, sum(1 for _ in iterator))])
                    .collect()
                )

                print("  Partition distribution:", file=sys.stderr)
                for idx, count in partition_counts:
                    print(f"    Partition {idx}: {count} rows", file=sys.stderr)

                print("  Showing first 5 rows:", file=sys.stderr)
                df_repartitioned.show(5, truncate=False)

            except Exception as e:  # pylint: disable=broad-except
                print(f"[ERROR] Failed processing {file_name}: {str(e)}", file=sys.stderr)
                import traceback
                traceback.print_exc(file=sys.stderr)

        print("[SUCCESS] All files processed", file=sys.stderr)

    except Exception as e:  # pylint: disable=broad-except
        print(f"[FATAL ERROR] Application failed: {str(e)}", file=sys.stderr)
        import traceback
        traceback.print_exc(file=sys.stderr)
        sys.exit(1)

    finally:
        if "spark" in locals():
            spark.stop()
            print("[INFO] Spark stopped", file=sys.stderr)


if __name__ == "__main__":
    main()
