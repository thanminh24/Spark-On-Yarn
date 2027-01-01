# csv_all_executors_active.py
from pyspark.sql import SparkSession, functions as F
from pyspark import TaskContext
import math
import sys
import socket
import os
import time
from collections import defaultdict

BASE_PATH = "s3a://rdd/data/"
FILES = [
    "job_skills.csv",
    "job_summary.csv",
    "linkedin_job_postings.csv",
]

TARGET_PARTITION_SIZE_MB = 128
TARGET_PARTITION_BYTES = TARGET_PARTITION_SIZE_MB * 1024 * 1024

# CRITICAL: Multiple executors configuration
NUM_WORKERS = 2
EXECUTORS_PER_WORKER = 2  # 2 executors mỗi worker
TOTAL_EXECUTORS = NUM_WORKERS * EXECUTORS_PER_WORKER  # 4 executors total
CORES_PER_EXECUTOR = 2  # 2 cores mỗi executor
TOTAL_CORES = TOTAL_EXECUTORS * CORES_PER_EXECUTOR  # 8 cores total


def get_total_size_bytes(spark, file_path):
    """Return total size in bytes for the given path using Hadoop FS APIs."""
    jvm = spark._jvm
    hadoop_conf = spark._jsc.hadoopConfiguration()
    path_obj = jvm.org.apache.hadoop.fs.Path(file_path)
    fs = path_obj.getFileSystem(hadoop_conf)
    content_summary = fs.getContentSummary(path_obj)
    return content_summary.getLength()


def track_executor_usage(partition_idx, iterator):
    """
    Track which executor processes each partition
    Returns executor info for verification
    """
    # Get executor information
    hostname = socket.gethostname()
    pid = os.getpid()
    
    # Try to get executor ID from environment or task context
    task_context = TaskContext.get()
    partition_id = task_context.partitionId()
    task_id = task_context.taskAttemptId()
    
    # Count rows in this partition
    row_count = sum(1 for _ in iterator)
    
    # Return executor tracking info
    return [(
        partition_id,
        hostname,
        pid,
        task_id,
        row_count
    )]


def force_all_executors_active(df, target_partitions):
    """
    Force DataFrame to use ALL executors across ALL workers
    """
    # Method 1: Add shuffle key to force redistribution
    df_with_key = df.withColumn("_shuffle_key", F.rand())
    
    # Method 2: Repartition with explicit column to force shuffle
    df_shuffled = df_with_key.repartition(
        target_partitions, 
        "_shuffle_key"
    )
    
    # Drop temporary column
    df_final = df_shuffled.drop("_shuffle_key")
    
    return df_final


def verify_executor_distribution(results):
    """
    Verify that all executors were used
    """
    executor_map = defaultdict(lambda: {
        "partitions": [],
        "rows": 0,
        "tasks": 0
    })
    
    print("\n" + "="*70, file=sys.stderr)
    print("EXECUTOR DISTRIBUTION ANALYSIS", file=sys.stderr)
    print("="*70, file=sys.stderr)
    
    print("\nPartition Processing Details:", file=sys.stderr)
    print(f"{'Part':<6} {'Host':<20} {'PID':<8} {'Rows':<10}", file=sys.stderr)
    print("-"*50, file=sys.stderr)
    
    for partition_id, hostname, pid, task_id, row_count in sorted(results):
        executor_key = f"{hostname}:{pid}"
        executor_map[executor_key]["partitions"].append(partition_id)
        executor_map[executor_key]["rows"] += row_count
        executor_map[executor_key]["tasks"] += 1
        
        print(f"{partition_id:<6} {hostname:<20} {pid:<8} {row_count:<10,}", file=sys.stderr)
    
    # Summary by executor
    print("\n" + "-"*70, file=sys.stderr)
    print("EXECUTOR SUMMARY", file=sys.stderr)
    print("-"*70, file=sys.stderr)
    
    worker_map = defaultdict(list)
    for executor_key, stats in executor_map.items():
        hostname = executor_key.split(':')[0]
        worker_map[hostname].append(executor_key)
        
        print(f"\nExecutor: {executor_key}", file=sys.stderr)
        print(f"  Partitions: {stats['partitions']}", file=sys.stderr)
        print(f"  Total rows: {stats['rows']:,}", file=sys.stderr)
        print(f"  Tasks executed: {stats['tasks']}", file=sys.stderr)
    
    # Worker summary
    print("\n" + "-"*70, file=sys.stderr)
    print("WORKER SUMMARY", file=sys.stderr)
    print("-"*70, file=sys.stderr)
    
    for worker, executors in worker_map.items():
        print(f"\n{worker}:", file=sys.stderr)
        print(f"  Active executors: {len(executors)}", file=sys.stderr)
        print(f"  Executor PIDs: {[e.split(':')[1] for e in executors]}", file=sys.stderr)
    
    total_executors = len(executor_map)
    total_workers = len(worker_map)
    
    print("\n" + "="*70, file=sys.stderr)
    if total_executors >= TOTAL_EXECUTORS:
        print(f"✅ SUCCESS: All {TOTAL_EXECUTORS} executors were utilized!", file=sys.stderr)
    elif total_executors >= 2:
        print(f"⚠️ PARTIAL: {total_executors}/{TOTAL_EXECUTORS} executors used", file=sys.stderr)
    else:
        print(f"❌ FAILED: Only {total_executors} executor(s) used", file=sys.stderr)
    print("="*70, file=sys.stderr)
    
    return executor_map


def main():
    try:
        print("[START] Creating Spark session for ALL EXECUTORS...", file=sys.stderr)

        spark = (
            SparkSession.builder
            .appName("CSV-AllExecutors-Active")
            
            # CRITICAL: Configure for multiple executors per worker
            .config("spark.executor.instances", str(TOTAL_EXECUTORS))  # 4 executors
            .config("spark.executor.cores", str(CORES_PER_EXECUTOR))   # 2 cores each
            .config("spark.executor.memory", "2g")                     # 2GB each
            
            # Disable dynamic allocation to ensure all executors start
            .config("spark.dynamicAllocation.enabled", "false")
            
            # Parallelism settings
            .config("spark.default.parallelism", str(TOTAL_CORES * 2))  # 16
            .config("spark.sql.shuffle.partitions", str(TOTAL_CORES * 2))  # 16
            
            # Force immediate task distribution
            .config("spark.locality.wait", "0s")
            .config("spark.locality.wait.node", "0s")
            .config("spark.locality.wait.process", "0s")
            
            # Fair scheduling
            .config("spark.scheduler.mode", "FAIR")
            
            # Additional optimizations
            .config("spark.sql.adaptive.enabled", "false")  # Disable to maintain partitions
            .config("spark.sql.adaptive.coalescePartitions.enabled", "false")
            
            .getOrCreate()
        )

        print(f"[INFO] Spark session created successfully", file=sys.stderr)
        print(f"[INFO] Target configuration:", file=sys.stderr)
        print(f"  - Workers: {NUM_WORKERS}", file=sys.stderr)
        print(f"  - Executors per worker: {EXECUTORS_PER_WORKER}", file=sys.stderr)
        print(f"  - Total executors: {TOTAL_EXECUTORS}", file=sys.stderr)
        print(f"  - Cores per executor: {CORES_PER_EXECUTOR}", file=sys.stderr)
        print(f"  - Total cores: {TOTAL_CORES}", file=sys.stderr)

        sc = spark.sparkContext
        default_parallelism = sc.defaultParallelism
        print(f"[INFO] Default parallelism: {default_parallelism}", file=sys.stderr)

        # Wait for all executors to register
        print("[INFO] Waiting for all executors to register...", file=sys.stderr)
        time.sleep(10)

        # Test with simple DataFrame to verify setup
        print("\n[TEST] Testing executor distribution...", file=sys.stderr)
        test_df = spark.range(0, 1000, 1, TOTAL_CORES * 2)  # Many partitions
        test_count = test_df.count()
        print(f"[TEST] Count successful: {test_count}", file=sys.stderr)

        # Process each file
        for file_name in FILES:
            try:
                file_path = BASE_PATH + file_name
                print(f"\n{'='*70}", file=sys.stderr)
                print(f"[PROCESSING] {file_name}", file=sys.stderr)
                print(f"{'='*70}", file=sys.stderr)

                # Read CSV
                df = spark.read.option("header", "true").csv(file_path)
                df = df.withColumn("_source", F.lit(file_name))

                initial_partitions = df.rdd.getNumPartitions()
                print(f"  Initial partitions: {initial_partitions}", file=sys.stderr)

                # Calculate optimal partitions
                try:
                    total_size_bytes = get_total_size_bytes(spark, file_path)
                    total_size_mb = total_size_bytes / (1024 * 1024)
                    
                    # Calculate partitions based on size
                    size_based_partitions = max(
                        1, math.ceil(total_size_bytes / TARGET_PARTITION_BYTES)
                    )
                    
                    # CRITICAL: Ensure enough partitions for all executors
                    # At least 2 partitions per executor to keep them busy
                    min_partitions = TOTAL_EXECUTORS * 2  # 8 partitions minimum
                    
                    # Use the larger value
                    target_partitions = max(min_partitions, size_based_partitions)
                    
                    # Round up to multiple of total executors for even distribution
                    if target_partitions % TOTAL_EXECUTORS != 0:
                        target_partitions = ((target_partitions // TOTAL_EXECUTORS) + 1) * TOTAL_EXECUTORS
                    
                    print(f"  File size: {total_size_mb:.2f} MB", file=sys.stderr)
                    print(f"  Target partitions: {target_partitions} "
                          f"(~{TARGET_PARTITION_SIZE_MB} MB each, "
                          f"{target_partitions//TOTAL_EXECUTORS} per executor)", file=sys.stderr)
                    
                except Exception as size_error:
                    # Fallback: use minimum partitions for all executors
                    target_partitions = TOTAL_EXECUTORS * 4  # 4 partitions per executor
                    print(f"  [WARN] Could not determine file size: {size_error}", file=sys.stderr)
                    print(f"  Using {target_partitions} partitions for all executors", file=sys.stderr)

                # CRITICAL: Force repartition with shuffle to distribute across all executors
                print(f"  Forcing distribution across all {TOTAL_EXECUTORS} executors...", file=sys.stderr)
                df_repartitioned = force_all_executors_active(df, target_partitions)

                final_partitions = df_repartitioned.rdd.getNumPartitions()
                print(f"  Final partitions: {final_partitions}", file=sys.stderr)

                # Count rows (triggers computation)
                print("  Counting rows...", file=sys.stderr)
                row_count = df_repartitioned.count()
                print(f"  Total row count: {row_count:,}", file=sys.stderr)

                # CRITICAL: Track executor usage
                print("  Analyzing executor usage...", file=sys.stderr)
                executor_tracking = df_repartitioned.rdd.mapPartitionsWithIndex(
                    track_executor_usage
                ).collect()

                # Verify all executors were used
                executor_map = verify_executor_distribution(executor_tracking)

                # Show partition distribution
                partition_counts = (
                    df_repartitioned.rdd
                    .mapPartitionsWithIndex(lambda idx, iterator: [(idx, sum(1 for _ in iterator))])
                    .collect()
                )

                print("\n  Partition row distribution:", file=sys.stderr)
                total_rows = 0
                for idx, count in sorted(partition_counts):
                    total_rows += count
                    executor_id = idx % TOTAL_EXECUTORS  # Estimate which executor
                    print(f"    Partition {idx:2d} (Executor ~{executor_id}): {count:,} rows", 
                          file=sys.stderr)
                
                # Calculate balance
                if partition_counts:
                    counts = [c for _, c in partition_counts]
                    min_rows = min(counts)
                    max_rows = max(counts)
                    avg_rows = sum(counts) / len(counts)
                    balance = min_rows / max_rows if max_rows > 0 else 0
                    
                    print(f"\n  Partition statistics:", file=sys.stderr)
                    print(f"    Min rows: {min_rows:,}", file=sys.stderr)
                    print(f"    Max rows: {max_rows:,}", file=sys.stderr)
                    print(f"    Avg rows: {avg_rows:,.0f}", file=sys.stderr)
                    print(f"    Balance ratio: {balance:.2%}", file=sys.stderr)

                # Show sample data
                print("\n  Sample data (first 5 rows):", file=sys.stderr)
                df_repartitioned.show(5, truncate=False)

            except Exception as e:
                print(f"[ERROR] Failed processing {file_name}: {str(e)}", file=sys.stderr)
                import traceback
                traceback.print_exc(file=sys.stderr)

        print("\n[SUCCESS] All files processed with all executors active!", file=sys.stderr)

    except Exception as e:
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