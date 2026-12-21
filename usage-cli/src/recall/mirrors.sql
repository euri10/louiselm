DELETE FROM mirrors;
WITH occurrences AS MATERIALIZED (
 SELECT id,session,native,kind,identity,
 row_number() OVER(PARTITION BY session,kind,identity ORDER BY ordinal) AS occurrence
 FROM events WHERE parent IS NULL
)
INSERT INTO mirrors
SELECT a.id,min(n.id) FROM occurrences a JOIN occurrences n
 USING(native,kind,identity,occurrence)
WHERE a.session='acp:'||a.native AND n.session!=a.session
GROUP BY a.id HAVING count(*)=1;
