import json
import os
from datetime import datetime, timezone
from functools import lru_cache

import boto3
from sqlalchemy import CheckConstraint, DateTime, Integer, String, Text, Uuid
from sqlalchemy import create_engine, event, text
from sqlalchemy.engine import URL
from sqlalchemy.orm import DeclarativeBase, Mapped, mapped_column, sessionmaker
from uuid import UUID


class Base(DeclarativeBase):
    pass


class Document(Base):
    __tablename__ = "documents"
    __table_args__ = (
        CheckConstraint(
            "statusz IN ('FELTOLTESRE_VAR', 'FELDOLGOZAS_ALATT', 'KESZ')",
            name="documents_statusz_check",
        ),
    )

    id: Mapped[UUID] = mapped_column(Uuid, primary_key=True)
    cim: Mapped[str] = mapped_column(String(240))
    tantargy: Mapped[str] = mapped_column(String(100), index=True)
    felev: Mapped[str] = mapped_column(String(80), index=True)
    cimkek: Mapped[str] = mapped_column(String(500), default="", server_default="")
    s3_kulcs: Mapped[str] = mapped_column(String(1024), unique=True)
    oldalszam: Mapped[int] = mapped_column(Integer, default=0, server_default="0")
    szovegkivonat: Mapped[str] = mapped_column(Text, default="", server_default="")
    statusz: Mapped[str] = mapped_column(
        String(24), default="FELTOLTESRE_VAR", server_default="FELTOLTESRE_VAR"
    )
    feltoltes_ideje: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=lambda: datetime.now(timezone.utc)
    )


def database_url():
    host = os.getenv("DB_HOST") or None
    if not host:
        return URL.create("sqlite", database=os.getenv("SQLITE_PATH", "documents.db"))

    return URL.create(
        "postgresql+psycopg2",
        username=os.getenv("DB_USER", "archive"),
        password=os.getenv("DB_PASSWORD"),
        host=host,
        port=int(os.getenv("DB_PORT", "5432")),
        database=os.getenv("DB_NAME", "archive"),
        query={"sslmode": os.getenv("DB_SSLMODE", "prefer"), "connect_timeout": "5"},
    )


engine = create_engine(database_url(), pool_pre_ping=True, pool_recycle=300)
Session = sessionmaker(engine)
secret_arn = os.getenv("DB_SECRET_ARN")


@lru_cache(maxsize=1)
def secrets_client():
    return boto3.client("secretsmanager")


if engine.dialect.name == "sqlite":
    @event.listens_for(engine, "connect")
    def enable_unicode_search(connection, record):
        connection.create_function("lower", 1, lambda value: value.lower() if value else value)


if secret_arn and engine.dialect.name == "postgresql":
    @event.listens_for(engine, "do_connect")
    def load_database_password(dialect, record, args, parameters):
        secret = secrets_client().get_secret_value(SecretId=secret_arn)
        credentials = json.loads(secret["SecretString"])
        parameters["user"] = credentials["username"]
        parameters["password"] = credentials["password"]


def init_database():
    with engine.begin() as connection:
        if engine.dialect.name == "postgresql":
            connection.execute(text("SELECT pg_advisory_xact_lock(80008501)"))
        Base.metadata.create_all(connection)


def get_db():
    with Session() as session:
        yield session
