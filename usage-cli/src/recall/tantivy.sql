-- Start with the shared event schema, but never maintain two keyword indexes.
DROP TRIGGER remove_text;
DROP TRIGGER remove_old_text;
DROP TRIGGER add_text;
DROP TRIGGER refresh_text;
DROP TABLE words;
DROP TABLE grams;
PRAGMA application_id=1280136531;

-- An opaque directory id binds this database to its own derived files.
-- The commit token changes even on retry of the same rolled-back generation.
CREATE TABLE tantivy(directory BLOB, stamp TEXT, generation INTEGER, rebuild INTEGER);
INSERT INTO tantivy VALUES(randomblob(16),NULL,-1,1);
CREATE TABLE dirty(event INTEGER PRIMARY KEY);
CREATE TRIGGER mark_insert AFTER INSERT ON events BEGIN
 INSERT OR IGNORE INTO dirty VALUES(new.rowid);
END;
CREATE TRIGGER mark_delete AFTER DELETE ON events BEGIN
 INSERT OR IGNORE INTO dirty VALUES(old.rowid);
END;
CREATE TRIGGER mark_update AFTER UPDATE OF body ON events BEGIN
 INSERT OR IGNORE INTO dirty VALUES(new.rowid);
END;
