import logging
import re
from contextlib import asynccontextmanager
from datetime import datetime
from typing import Annotated, Literal
from unicodedata import normalize
from uuid import UUID, uuid4

from botocore.exceptions import BotoCoreError, ClientError
from fastapi import Depends, FastAPI, HTTPException, Query
from pydantic import BaseModel, ConfigDict, Field, field_validator
from sqlalchemy import case, func, or_, select
from sqlalchemy.orm import Session

from database import Document, get_db, init_database
from s3_service import presigned_download, presigned_upload


logger = logging.getLogger(__name__)
DbSession = Annotated[Session, Depends(get_db)]
Status = Literal["FELTOLTESRE_VAR", "FELDOLGOZAS_ALATT", "KESZ"]


@asynccontextmanager
async def lifespan(app: FastAPI):
    init_database()
    yield


app = FastAPI(title="Hallgatói jegyzet- és PDF-archiváló API", lifespan=lifespan)


class UploadRequest(BaseModel):
    model_config = ConfigDict(str_strip_whitespace=True, extra="forbid")

    cim: str = Field(min_length=1, max_length=240)
    tantargy: str = Field(min_length=1, max_length=100)
    felev: str = Field(min_length=1, max_length=80)
    cimkek: str = Field(default="", max_length=500)
    fajlnev: str = Field(min_length=5, max_length=160)

    @field_validator("cim", "tantargy", "felev", "cimkek", "fajlnev")
    @classmethod
    def normalize_text(cls, value):
        if re.search(r"[\x00-\x1f\x7f]", value):
            raise ValueError("A mező vezérlőkaraktert tartalmaz")
        return normalize("NFC", value)

    @field_validator("fajlnev")
    @classmethod
    def validate_filename(cls, filename):
        if "/" in filename or "\\" in filename or not filename.lower().endswith(".pdf"):
            raise ValueError("PDF-fájlnév szükséges, könyvtárnév nélkül")
        return filename[:-4] + ".pdf"


class UploadLink(BaseModel):
    document_id: UUID
    s3_kulcs: str
    upload_url: str


class DownloadLink(BaseModel):
    download_url: str


class DocumentView(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: UUID
    cim: str
    tantargy: str
    felev: str
    cimkek: str
    s3_kulcs: str
    oldalszam: int
    szovegkivonat: str
    statusz: Status
    feltoltes_ideje: datetime


class SubjectStats(BaseModel):
    tantargy: str
    jegyzetek: int


class ArchiveStats(BaseModel):
    osszes_jegyzet: int
    feldolgozott_jegyzet: int
    osszes_indexelt_oldal: int
    aktiv_tantargyak: int
    tantargyankent: list[SubjectStats]


def key_segment(value):
    return re.sub(r"[^\w .-]", "_", value).strip(" .") or "_"


@app.get("/health")
@app.get("/api/health")
def health():
    return {"status": "healthy"}


@app.post("/api/documents/presigned-upload", response_model=UploadLink, status_code=201)
def create_upload(payload: UploadRequest, db: DbSession):
    document_id = uuid4()
    s3_key = (
        f"jegyzetek/{key_segment(payload.felev)}/{key_segment(payload.tantargy)}"
        f"/{document_id}_{payload.fajlnev}"
    )
    if len(s3_key.encode("utf-8")) > 1024:
        raise HTTPException(422, "Az S3 objektumkulcs túl hosszú")

    try:
        url = presigned_upload(s3_key)
    except (BotoCoreError, ClientError, ValueError) as error:
        logger.error("Az S3 feltöltési link nem állítható elő: %s", type(error).__name__)
        raise HTTPException(503, "Az S3 feltöltési szolgáltatás nem érhető el") from error

    db.add(
        Document(
            id=document_id,
            cim=payload.cim,
            tantargy=payload.tantargy,
            felev=payload.felev,
            cimkek=payload.cimkek,
            s3_kulcs=s3_key,
            statusz="FELDOLGOZAS_ALATT",
        )
    )
    db.commit()
    return UploadLink(document_id=document_id, s3_kulcs=s3_key, upload_url=url)


@app.get("/api/documents", response_model=list[DocumentView])
def list_documents(
    db: DbSession,
    q: Annotated[str, Query(max_length=500)] = "",
    tantargy: Annotated[str | None, Query(max_length=100)] = None,
    felev: Annotated[str | None, Query(max_length=80)] = None,
):
    statement = select(Document).order_by(Document.feltoltes_ideje.desc(), Document.id.desc())
    keyword = normalize("NFC", q.strip())
    if keyword:
        statement = statement.where(
            or_(
                Document.cim.icontains(keyword, autoescape=True),
                Document.cimkek.icontains(keyword, autoescape=True),
                Document.szovegkivonat.icontains(keyword, autoescape=True),
            )
        )
    if tantargy:
        statement = statement.where(Document.tantargy == tantargy)
    if felev:
        statement = statement.where(Document.felev == felev)
    return db.scalars(statement).all()


@app.get("/api/documents/{doc_id}/download", response_model=DownloadLink)
def download_document(doc_id: UUID, db: DbSession):
    document = db.get(Document, doc_id)
    if document is None:
        raise HTTPException(404, "A jegyzet nem található")

    try:
        return DownloadLink(download_url=presigned_download(document.s3_kulcs))
    except (BotoCoreError, ClientError, ValueError) as error:
        logger.error("Az S3 letöltési link nem állítható elő: %s", type(error).__name__)
        raise HTTPException(503, "Az S3 letöltési szolgáltatás nem érhető el") from error


@app.get("/api/stats", response_model=ArchiveStats)
def archive_stats(db: DbSession):
    grouped = db.execute(
        select(
            Document.tantargy,
            func.count(),
            func.sum(case((Document.statusz == "KESZ", 1), else_=0)),
            func.sum(case((Document.statusz == "KESZ", Document.oldalszam), else_=0)),
        )
        .group_by(Document.tantargy)
        .order_by(func.count().desc(), Document.tantargy)
    ).all()
    return ArchiveStats(
        osszes_jegyzet=sum(count for _, count, _, _ in grouped),
        feldolgozott_jegyzet=sum(ready for _, _, ready, _ in grouped),
        osszes_indexelt_oldal=sum(pages for _, _, _, pages in grouped),
        aktiv_tantargyak=len(grouped),
        tantargyankent=[
            SubjectStats(tantargy=subject, jegyzetek=count)
            for subject, count, _, _ in grouped
        ],
    )
