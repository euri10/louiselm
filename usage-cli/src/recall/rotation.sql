-- Keep the best pair from each family in relevance order, then its next
-- pair, and so on. Use the same rounds for input lists and the merged list.
, rounds AS (
 SELECT *, (row_number() OVER (PARTITION BY root ORDER BY relevance)-1)/2 AS turn,
        count(*) OVER (PARTITION BY root) AS family_size
 FROM choices
)
SELECT *,row_number() OVER (ORDER BY turn,relevance) AS result_rank,
       family_size-2*(turn+1) AS later_round_hits
FROM rounds ORDER BY turn,relevance
