from pyspark.sql import SparkSession

# 1. Khởi tạo SparkSession (sử dụng spark-defaults.conf)
spark = (SparkSession.builder
         .appName("ParquetToCSV")
         .config("spark.hadoop.fs.s3a.access.key", "minioadmin")
         .config("spark.hadoop.fs.s3a.secret.key", "minioadmin123")
         .config("spark.hadoop.fs.s3a.aws.credentials.provider", "org.apache.hadoop.fs.s3a.SimpleAWSCredentialsProvider")
         .config("spark.hadoop.fs.s3a.path.style.access", "true")
         .getOrCreate())

# 2. Đọc dữ liệu Parquet từ MinIO
parquet_path = "s3a://transfer/orders_parquet"
df = spark.read.parquet(parquet_path)

# 3. Ghi dữ liệu ra CSV (local)
output_csv_path = "s3a://transfer/Try"
df.coalesce(1) \
  .write \
  .option("header", "true") \
  .mode("overwrite") \
  .csv(output_csv_path)

# 4. Dừng SparkSession
spark.stop()
