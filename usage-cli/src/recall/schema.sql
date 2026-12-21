CREATE TABLE meta(key TEXT PRIMARY KEY,value INTEGER NOT NULL);
INSERT INTO meta VALUES('generation',0);
CREATE TABLE sources(id TEXT PRIMARY KEY,format TEXT,path TEXT,state TEXT,newest INTEGER,diagnostics TEXT);
CREATE TABLE events(
 id TEXT UNIQUE NOT NULL, session TEXT NOT NULL, native TEXT NOT NULL,
 source TEXT REFERENCES sources(id), line INTEGER, ordinal INTEGER, time INTEGER,
 project TEXT, parent TEXT, rpc TEXT, kind TEXT, body TEXT, own_output INTEGER,
 tool TEXT, identity TEXT, UNIQUE(session,ordinal)
);
CREATE VIRTUAL TABLE words USING fts5(message,summary,invocation,output,tokenize='unicode61');
CREATE VIRTUAL TABLE grams USING fts5(message,summary,invocation,output,tokenize='trigram');
PRAGMA user_version=2;
PRAGMA application_id=1280136530;
CREATE TRIGGER remove_text AFTER DELETE ON events BEGIN
 DELETE FROM words WHERE rowid=old.rowid;
 DELETE FROM grams WHERE rowid=old.rowid;
END;
CREATE TRIGGER add_text AFTER INSERT ON events BEGIN
 INSERT INTO words(rowid,message,summary,invocation,output) VALUES(
 new.rowid,CASE WHEN new.kind IN ('user','agent','thought') THEN new.body END,
 CASE WHEN new.kind='plan' THEN new.body END,
 CASE WHEN new.kind='tool_call' THEN new.body END,
 CASE WHEN new.kind='tool_output' THEN new.body END);
 INSERT INTO grams(rowid,message,summary,invocation,output)
 SELECT rowid,message,summary,invocation,output FROM words WHERE rowid=new.rowid;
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

-- Rules can change after the original log has been pruned.
CREATE TRIGGER refresh_text AFTER UPDATE OF body ON events BEGIN
 UPDATE words SET
 message=CASE WHEN new.kind IN ('user','agent','thought') THEN new.body END,
 summary=CASE WHEN new.kind='plan' THEN new.body END,
 invocation=CASE WHEN new.kind='tool_call' THEN new.body END,
 output=CASE WHEN new.kind='tool_output' THEN new.body END
 WHERE rowid=new.rowid;
 UPDATE grams SET (message,summary,invocation,output)=
 (SELECT message,summary,invocation,output FROM words WHERE rowid=new.rowid)
 WHERE rowid=new.rowid;
END;
