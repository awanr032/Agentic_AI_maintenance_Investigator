# S3 bucket backing src/store.py's S3 mode (STORE_S3_BUCKET) — shared by
# any agent Lambda that needs the validated corpus (currently: Query Agent).
# Bucket names are globally unique across ALL of AWS, not just this
# account, so a random suffix avoids a name collision with someone else's
# bucket rather than requiring you to hand-pick a unique name.

resource "random_id" "store_bucket_suffix" {
  byte_length = 4
}

resource "aws_s3_bucket" "store" {
  bucket = "agentic-ai-maintenance-investigator-store-${random_id.store_bucket_suffix.hex}"
}

# No public access whatsoever — every reader/writer is a Lambda function
# authenticated via its own IAM role, never an anonymous HTTP request the
# way the Function URLs are. This is a private data bucket, not a website.
resource "aws_s3_bucket_public_access_block" "store" {
  bucket                  = aws_s3_bucket.store.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# [Tampering] Every overwrite or delete keeps the previous version, so a bad
# write (a buggy or abused Pattern Agent run overwriting
# patterns/findings.json, or a mistaken migration) can be rolled back.
resource "aws_s3_bucket_versioning" "store" {
  bucket = aws_s3_bucket.store.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Keep versioning from growing storage forever: old versions expire after 90 days.
resource "aws_s3_bucket_lifecycle_configuration" "store" {
  bucket = aws_s3_bucket.store.id
  rule {
    id     = "expire-noncurrent-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 90
    }
  }
  depends_on = [aws_s3_bucket_versioning.store]
}

# [Information disclosure] Encryption at rest, stated explicitly rather than
# relying on the S3 default.
resource "aws_s3_bucket_server_side_encryption_configuration" "store" {
  bucket = aws_s3_bucket.store.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# [Information disclosure / Tampering] Refuse any request not made over TLS.
resource "aws_s3_bucket_policy" "store_tls_only" {
  bucket = aws_s3_bucket.store.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.store.arn, "${aws_s3_bucket.store.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.store]
}

output "store_bucket_name" {
  value       = aws_s3_bucket.store.bucket
  description = "Run scripts/migrate_store_to_s3.py --bucket <this> to upload your existing local data."
}
