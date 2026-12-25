-- Lists are inserted in input order, then by rank. The first rowid breaks
-- ties even when a Session's best event comes from a later query.
WITH hits AS (
 SELECT *,
   row_number() OVER (PARTITION BY sid ORDER BY query_rank,q) AS choice,
   json_group_array(q) OVER (PARTITION BY sid ORDER BY q
     ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS queries,
   sum(vote * 1.0 / (60 + query_rank)) OVER (PARTITION BY sid ORDER BY query_rank,q
     ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS fusion,
   min(rowid) OVER (PARTITION BY sid) AS encounter
 FROM temp.query_hits
),
rounds AS (
 SELECT *,
   row_number() OVER (ORDER BY fusion DESC,encounter) AS merged_rank,
   row_number() OVER (PARTITION BY root ORDER BY fusion DESC,encounter) AS rotation
 FROM hits WHERE choice=1
)
SELECT id,session,kind,path,line,event,final_score,matched,agent,project,time,
       keyword_rank,semantic_rank,position,session_rank,queries,
       session_rank<>query_rank OR merged_rank<>row_number() OVER (ORDER BY rotation,merged_rank)
FROM rounds ORDER BY rotation,merged_rank
