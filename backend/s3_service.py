import os
from functools import lru_cache
from urllib.parse import quote

import boto3
from botocore.config import Config


@lru_cache(maxsize=1)
def s3_client():
    return boto3.client(
        "s3",
        region_name=os.getenv("AWS_DEFAULT_REGION", "eu-central-1"),
        config=Config(
            signature_version="s3v4",
            s3={"addressing_style": "virtual", "us_east_1_regional_endpoint": "regional"},
        ),
    )


def bucket_name():
    bucket = os.getenv("S3_BUCKET")
    if not bucket:
        raise ValueError("S3_BUCKET nincs beállítva")
    return bucket


def presigned_upload(s3_key):
    return s3_client().generate_presigned_url(
        "put_object",
        Params={"Bucket": bucket_name(), "Key": s3_key, "ContentType": "application/pdf"},
        ExpiresIn=900,
    )


def presigned_download(s3_key):
    filename = s3_key.rsplit("/", 1)[-1].partition("_")[2] or "jegyzet.pdf"
    return s3_client().generate_presigned_url(
        "get_object",
        Params={
            "Bucket": bucket_name(),
            "Key": s3_key,
            "ResponseContentDisposition": f"attachment; filename*=UTF-8''{quote(filename, safe='')}",
        },
        ExpiresIn=900,
    )
