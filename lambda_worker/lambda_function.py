import json
import logging
import os
from contextlib import closing
from functools import lru_cache
from pathlib import Path
from tempfile import TemporaryDirectory
from unicodedata import normalize
from urllib.parse import unquote_plus

import boto3
import psycopg2
from pypdf import PdfReader


logger = logging.getLogger(__name__)
logger.setLevel(logging.INFO)
MAX_PDF_BYTES = 25 * 1024 * 1024


@lru_cache(maxsize=1)
def s3_client():
    return boto3.client("s3")


@lru_cache(maxsize=1)
def secrets_client():
    return boto3.client("secretsmanager")


def connect_database():
    username = os.getenv("DB_USER", "archive")
    password = os.getenv("DB_PASSWORD")
    if secret_arn := os.getenv("DB_SECRET_ARN"):
        secret = secrets_client().get_secret_value(SecretId=secret_arn)
        credentials = json.loads(secret["SecretString"])
        username = credentials["username"]
        password = credentials["password"]

    return psycopg2.connect(
        host=os.environ["DB_HOST"],
        port=int(os.getenv("DB_PORT", "5432")),
        dbname=os.getenv("DB_NAME", "archive"),
        user=username,
        password=password,
        sslmode=os.getenv("DB_SSLMODE", "require"),
        connect_timeout=5,
        options="-c statement_timeout=15000",
    )


def pdf_metadata(bucket, key):
    s3 = s3_client()
    size = s3.head_object(Bucket=bucket, Key=key)["ContentLength"]
    if size > MAX_PDF_BYTES:
        raise ValueError("A PDF mérete túllépi a 25 MB-os feldolgozási korlátot")

    with TemporaryDirectory(dir="/tmp") as temporary:
        path = Path(temporary) / "document.pdf"
        s3.download_file(bucket, key, str(path))
        with path.open("rb") as pdf:
            reader = PdfReader(pdf)
            page_count = len(reader.pages)
            content = " ".join(page.extract_text() or "" for page in reader.pages[:3])

    excerpt = " ".join(content.replace("\x00", "").split())
    return page_count, normalize("NFC", excerpt)[:600]


def process_record(record):
    bucket = record["s3"]["bucket"]["name"]
    key = unquote_plus(record["s3"]["object"]["key"])
    expected_bucket = os.getenv("S3_BUCKET")
    if (expected_bucket and bucket != expected_bucket) or not (
        key.startswith("jegyzetek/") and key.endswith(".pdf")
    ):
        return False

    with closing(connect_database()) as connection, connection, connection.cursor() as cursor:
        cursor.execute("SELECT id FROM documents WHERE s3_kulcs = %s FOR UPDATE", (key,))
        if cursor.fetchone() is None:
            logger.warning("Az S3 eseményhez nem tartozik dokumentumrekord")
            return False

        page_count, excerpt = pdf_metadata(bucket, key)
        cursor.execute(
            """
            UPDATE documents
            SET oldalszam = %s, szovegkivonat = %s, statusz = 'KESZ'
            WHERE s3_kulcs = %s
            """,
            (page_count, excerpt, key),
        )
    return True


def lambda_handler(event, context):
    processed = 0
    errors = 0
    for record in event.get("Records", []):
        try:
            processed += process_record(record)
        except Exception:
            logger.exception("A PDF feldolgozása sikertelen")
            errors += 1
    if errors:
        raise RuntimeError(f"{errors} S3 esemény feldolgozása sikertelen")
    return {"feldolgozva": processed}
