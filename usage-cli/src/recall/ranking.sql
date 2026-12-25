-- Rank before collapsing Sessions so --explain keeps the original leg ranks.
winners AS (
 SELECT *,row_number() OVER (ORDER BY position) AS session_rank
 FROM (SELECT *,min(position) OVER (PARTITION BY sid) AS first_hit FROM ordered)
 WHERE position=first_hit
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
rounds AS (
 SELECT winners.*,root,row_number() OVER (PARTITION BY root ORDER BY position) AS turn
 FROM winners JOIN roots ON origin=sid
)
SELECT id,session,kind,path,line,event,final_score,matched,agent,project,time,
       CASE WHEN score IS NOT NULL THEN coalesce(kr,position) END AS keyword_rank,
       CASE WHEN similarity IS NOT NULL THEN coalesce(sr,position) END AS semantic_rank,
       position,session_rank,sid,root,turn
FROM rounds ORDER BY turn,position
