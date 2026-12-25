-- Lists are inserted in input order, then by rank. The first rowid breaks
-- ties even when a Session's best event comes from a later query.
WITH hits AS (
 SELECT *,
   max(truncated) OVER (PARTITION BY root) AS input_truncated,
   row_number() OVER (PARTITION BY sid ORDER BY result_rank,q) AS choice,
   json_group_array(q) OVER (PARTITION BY sid ORDER BY q
     ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS queries,
   sum(vote * 1.0 / (60 + result_rank)) OVER (PARTITION BY sid ORDER BY result_rank,q
     ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS fusion,
   min(rowid) OVER (PARTITION BY sid) AS encounter
 FROM temp.query_hits
),
choices AS (
 SELECT id,session,kind,path,line,event,final_score,matched,agent,project,time,
        keyword_rank,semantic_rank,position,session_rank,sid,root,queries,input_truncated,
        row_number() OVER (ORDER BY fusion DESC,encounter) AS relevance,
        session_rank<>result_rank AS leg_moved
 FROM hits WHERE choice=1
)
