CREATE EXTENSION IF NOT EXISTS "pgcrypto";

CREATE TABLE IF NOT EXISTS notes (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    title VARCHAR(255) NOT NULL,
    subject VARCHAR(120) NOT NULL,
    semester VARCHAR(20) NOT NULL,
    tags TEXT[] DEFAULT '{}',
    s3_key VARCHAR(512) UNIQUE NOT NULL,
    status VARCHAR(20) NOT NULL DEFAULT 'PENDING',
    page_count INTEGER,
    extracted_text TEXT,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);


CREATE INDEX IF NOT EXISTS idx_notes_search ON notes
USING GIN (
    to_tsvector('hungarian', coalesce(title, '') || ' ' || coalesce(subject, '') || ' ' || coalesce(extracted_text, ''))
); 