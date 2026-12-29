-- Rank before collapsing Sessions so --explain keeps the original leg ranks.
-- Position is a unique row number. With one min(), SQLite takes all
-- other columns from the event at that minimum.
winners AS (
 SELECT *,row_number() OVER (ORDER BY min(position)) AS session_rank
 FROM ordered GROUP BY sid
),
-- Follow links even through Sessions excluded by the query. UNION stops
-- cycles. A missing parent is itself the last known ancestor.
ancestors(origin,node,next_id) AS (
 SELECT sid,sid,parent FROM winners
 UNION
 SELECT origin,next_id,coalesce(
   (SELECT parent_id FROM session_data WHERE session_id=next_id),
   (SELECT parent FROM events WHERE session=next_id ORDER BY ordinal LIMIT 1))
 FROM ancestors WHERE next_id IS NOT NULL
),
roots AS (
 SELECT origin,coalesce(max(node) FILTER (WHERE next_id IS NULL),origin) AS root
 FROM ancestors GROUP BY origin
),
choices AS (
 SELECT id,session,kind,path,line,event,final_score,matched,agent,project,time,
        CASE WHEN score IS NOT NULL THEN coalesce(kr,position) END AS keyword_rank,
        CASE WHEN similarity IS NOT NULL THEN coalesce(sr,position) END AS semantic_rank,
        position,session_rank,sid,root,session_rank AS relevance,0 AS leg_moved
 FROM winners JOIN roots ON origin=sid
 WHERE root=coalesce(?,root)
)
