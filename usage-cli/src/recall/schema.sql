CREATE TABLE meta(key TEXT PRIMARY KEY,value INTEGER NOT NULL);
INSERT INTO meta VALUES('generation',0),('index_id',random());
CREATE TABLE sources(id TEXT PRIMARY KEY,format TEXT,path TEXT,state TEXT,newest INTEGER,diagnostics TEXT);
CREATE TABLE events(
 id TEXT UNIQUE NOT NULL, session TEXT NOT NULL, native TEXT NOT NULL,
 source TEXT REFERENCES sources(id), line INTEGER, ordinal INTEGER, time INTEGER,
 project TEXT, parent TEXT, rpc TEXT, kind TEXT, body TEXT, own_output INTEGER,
 tool TEXT, identity TEXT, UNIQUE(session,ordinal)
);
-- Both tokenizers read the same redacted body for snippets and rebuilds.
CREATE VIEW search_text AS
 SELECT rowid AS rowid,
 CASE WHEN kind IN ('user','agent','thought') THEN body END AS message,
 CASE WHEN kind='plan' THEN body END AS summary,
 CASE WHEN kind='tool_call' THEN body END AS invocation,
 CASE WHEN kind='tool_output' THEN body END AS output
 FROM events;
CREATE VIRTUAL TABLE words USING fts5(message,summary,invocation,output,content='search_text',tokenize='unicode61');
-- One byte limit for both trigger writes and FTS5 rebuilds after forget
-- or redaction. Exactly one search column holds the redacted event body.
CREATE VIEW short_text AS
 SELECT * FROM search_text
 WHERE length(CAST(coalesce(message,summary,invocation,output) AS BLOB)) <= 4096;
CREATE VIRTUAL TABLE grams USING fts5(message,summary,invocation,output,content='short_text',tokenize='trigram');
PRAGMA user_version=3;
PRAGMA application_id=1280136530;

-- External-content deletes must see the old text. Redaction can replace
-- a retained body even after its source log has gone.
CREATE TRIGGER remove_text BEFORE DELETE ON events BEGIN
 DELETE FROM words WHERE rowid=old.rowid;
 DELETE FROM grams WHERE rowid=old.rowid;
END;
CREATE TRIGGER remove_old_text BEFORE UPDATE OF body ON events BEGIN
 DELETE FROM words WHERE rowid=old.rowid;
 DELETE FROM grams WHERE rowid=old.rowid;
END;
CREATE TRIGGER add_text AFTER INSERT ON events BEGIN
 INSERT INTO words(rowid,message,summary,invocation,output) SELECT * FROM search_text WHERE rowid=new.rowid;
 INSERT INTO grams(rowid,message,summary,invocation,output) SELECT * FROM short_text WHERE rowid=new.rowid;
END;
CREATE TRIGGER refresh_text AFTER UPDATE OF body ON events BEGIN
 INSERT INTO words(rowid,message,summary,invocation,output) SELECT * FROM search_text WHERE rowid=new.rowid;
 INSERT INTO grams(rowid,message,summary,invocation,output) SELECT * FROM short_text WHERE rowid=new.rowid;
END;

-- Match repeated text occurrence by occurrence, within a single native id.
-- Keep every physical citation addressable even when a proxy copy is hidden.
CREATE TABLE mirrors(proxy TEXT PRIMARY KEY,canonical TEXT UNIQUE);
CREATE INDEX by_identity ON events(native,kind,identity);

CREATE INDEX by_source ON events(source);
CREATE TABLE checkpoints(
 source TEXT PRIMARY KEY REFERENCES sources(id), digest TEXT NOT NULL,
 bytes INTEGER NOT NULL, lines INTEGER NOT NULL, context TEXT NOT NULL
);
CREATE TABLE forgotten(id TEXT PRIMARY KEY);
INSERT INTO meta VALUES('redaction_version',1);
