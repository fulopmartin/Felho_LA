import os
import uuid
from typing import List, Optional

import boto3
from botocore.config import Config
from dotenv import load_dotenv
from fastapi import FastAPI, HTTPException, Query
from fastapi.middleware.cors import CORSMiddleware
import psycopg2
from psycopg2.extras import RealDictCursor
from pydantic import BaseModel

load_dotenv()

DATABASE_URL = os.getenv("DATABASE_URL")
AWS_REGION = os.getenv("AWS_REGION", "eu-north-1")
S3_BUCKET_NAME = os.getenv("S3_BUCKET_NAME", "jegyzetek")
S3_ENDPOINT_URL = os.getenv("S3_ENDPOINT_URL")  # None éles AWS-en
S3_PUBLIC_ENDPOINT_URL = os.getenv("S3_PUBLIC_ENDPOINT_URL")

app = FastAPI(title="Jegyzetarchíváló Portál API")

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=False,
    allow_methods=["*"],
    allow_headers=["*"],
)


def get_db_conn():
    return psycopg2.connect(DATABASE_URL, cursor_factory=RealDictCursor)

def get_s3_client(for_public_url: bool = False):
    endpoint = S3_PUBLIC_ENDPOINT_URL if (for_public_url and S3_PUBLIC_ENDPOINT_URL) else S3_ENDPOINT_URL
    kwargs = {
        "region_name": AWS_REGION,
        "config": Config(
            signature_version="s3v4",
            s3={"addressing_style": "path"} if endpoint else {},
        ),
    }
    if endpoint:
        kwargs["endpoint_url"] = endpoint
        kwargs["aws_access_key_id"] = os.getenv("AWS_ACCESS_KEY_ID", "test")
        kwargs["aws_secret_access_key"] = os.getenv("AWS_SECRET_ACCESS_KEY", "test")
    return boto3.client("s3", **kwargs)

class NoteUploadRequest(BaseModel):
    title: str
    subject: str
    semester: str
    filename: str
    tags: List[str] = []


# 1. Healthcheck az AWS Application Load Balancerhez (ALB)
@app.get("/health")
def health_check():
    return {"status": "ok"}


# 2. Feltöltési Presigned URL generálása + metaadat mentése DB-be
@app.post("/notes/upload-url")
def create_upload_url(payload: NoteUploadRequest):
    if not payload.filename.lower().endswith(".pdf"):
        raise HTTPException(status_code=400, detail="Csak PDF fájl tölthető fel.")

    note_id = str(uuid.uuid4())
    s3_key = f"pdfs/{note_id}_{payload.filename}"

    s3 = get_s3_client(for_public_url=True)
    presigned_url = s3.generate_presigned_url(
        "put_object",
        Params={
            "Bucket": S3_BUCKET_NAME,
            "Key": s3_key,
            "ContentType": "application/pdf",
        },
        ExpiresIn=300,
    )

    conn = get_db_conn()
    try:
        with conn.cursor() as cur:
            cur.execute(
                """
                INSERT INTO notes (id, title, subject, semester, s3_key, tags)
                VALUES (%s, %s, %s, %s, %s, %s)
                RETURNING id, title, subject, semester, s3_key, tags, status, created_at;
                """,
                (
                    note_id,
                    payload.title,
                    payload.subject,
                    payload.semester,
                    s3_key,
                    payload.tags,
                ),
            )
            note = cur.fetchone()
        conn.commit()
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=500, detail=f"Adatbázis hiba: {str(e)}")
    finally:
        conn.close()

    return {"note": note, "upload_url": presigned_url}


# 3. Jegyzetek listázása és keresése
@app.get("/notes")
def list_notes(q: Optional[str] = Query(default=None, description="Keresőszó")):
    conn = get_db_conn()
    try:
        with conn.cursor() as cur:
            if q:
                cur.execute(
                    """
                    SELECT * FROM notes
                    WHERE title ILIKE %s
                       OR subject ILIKE %s
                       OR semester ILIKE %s
                       OR %s = ANY(tags)
                    ORDER BY created_at DESC;
                    """,
                    (f"%{q}%", f"%{q}%", f"%{q}%", q),
                )
            else:
                cur.execute("SELECT * FROM notes ORDER BY created_at DESC;")
            rows = cur.fetchall()
    finally:
        conn.close()
    return {"notes": rows}


# 4. Letöltési Presigned URL generálása egy adott jegyzethez
@app.get("/notes/{note_id}/download")
def get_download_url(note_id: str):
    conn = get_db_conn()
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT s3_key, title FROM notes WHERE id = %s;", (note_id,))
            note = cur.fetchone()
    finally:
        conn.close()

    if not note:
        raise HTTPException(status_code=404, detail="A jegyzet nem található.")

    s3 = get_s3_client(for_public_url=True)
    download_url = s3.generate_presigned_url(
        "get_object",
        Params={"Bucket": S3_BUCKET_NAME, "Key": note["s3_key"]},
        ExpiresIn=300,
    )
    return {"title": note["title"], "download_url": download_url}

# 5. Jegyzet törlése (S3-ból és adatbázisból is)
@app.delete("/notes/{note_id}")
def delete_note(note_id: str):
    conn = get_db_conn()
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT s3_key FROM notes WHERE id = %s;", (note_id,))
            note = cur.fetchone()

            if not note:
                raise HTTPException(status_code=404, detail="A jegyzet nem található.")

            s3 = get_s3_client()
            s3.delete_object(Bucket=S3_BUCKET_NAME, Key=note["s3_key"])

            cur.execute("DELETE FROM notes WHERE id = %s;", (note_id,))
        conn.commit()
    except HTTPException:
        raise
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=500, detail=f"Törlési hiba: {str(e)}")
    finally:
        conn.close()

    return {"message": "A jegyzet sikeresen törölve.", "id": note_id}