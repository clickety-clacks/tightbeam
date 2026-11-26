-- 294 open assignments across 118 holders. The first 58 hold three and
-- the remaining 60 hold two. Weighted counts include pending wakes.
CREATE TEMP TABLE holder_counts AS
WITH RECURSIVE holders(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM holders WHERE i<117)
SELECT i, CASE i WHEN 0 THEN 86842 WHEN 1 THEN 2001 WHEN 58 THEN 3805
                 ELSE CASE WHEN i<58 THEN 2000 ELSE 1700 END END AS total,
       CASE WHEN (i BETWEEN 1 AND 57) OR (i BETWEEN 58 AND 63) THEN 4 ELSE 3 END AS pending
FROM holders;

INSERT INTO users(userId,isAdmin,createdAt) VALUES ('fixture',0,1);
INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,provider,model,host,createdAt,updatedAt)
SELECT 'holder-'||i,'Holder '||i,'fixture','user:fixture','default',
       'codex','openai','fixture','fixture-host',1,1
FROM holder_counts;
INSERT INTO work_items(id,title,ownerUserId,state,createdByUser,createdAt)
VALUES ('fixture-item','Fixture work','fixture','open','fixture',1);

INSERT INTO assignments(id,holderKey,subject,state,openedAt,openedByUser,workItemId)
WITH RECURSIVE assignments_n(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM assignments_n WHERE i<293)
SELECT 'assignment-'||i,'holder-'||(i%118),'Fixture work','open',FIXTURE_AT-7200000,'fixture','fixture-item'
FROM assignments_n;

INSERT INTO wakes(wakeId,sessionKey,origin,consumer,prompt,dueAt,state,createdAt,
                  firedAt,canceledAt,assignmentId,creatorSessionKey)
WITH RECURSIVE history(holder,i,total,pending) AS (
  SELECT i,1,total,pending FROM holder_counts
  UNION ALL SELECT holder,i+1,total,pending FROM history WHERE i<total
)
SELECT 'history-'||holder||'-'||i,'holder-'||holder,'session:fixture','prompt','Fixture wake',
       CASE WHEN i<=pending THEN FIXTURE_AT+3600000 ELSE FIXTURE_AT-90000000+i*10 END,
       CASE WHEN i<=pending THEN 'pending' WHEN i%2=0 THEN 'fired' ELSE 'canceled' END,
       FIXTURE_AT-90000000+i*10,
       CASE WHEN i>pending AND i%2=0 THEN FIXTURE_AT-90000000+i*10 END,
       CASE WHEN i>pending AND i%2=1 THEN FIXTURE_AT-90000000+i*10 END,
       CASE WHEN i%3=0 THEN 'assignment-'||holder END,
       CASE WHEN i>pending THEN 'holder-'||holder ELSE 'holder-117' END
FROM history;

INSERT INTO turns(sessionKey,messageId,origin,prompt,status,createdAt,startedAt,endedAt,publishedAt,assignmentId)
WITH RECURSIVE history(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM history WHERE i<599999)
SELECT 'holder-'||(i%118),'history-turn-'||i,'user:fixture','Fixture turn','delivered',
       FIXTURE_AT-90000000+i*10,FIXTURE_AT-90000000+i*10,FIXTURE_AT-90000000+i*10+5,
       FIXTURE_AT-90000000+i*10+5,CASE WHEN i%7=0 THEN 'assignment-'||(i%294) END
FROM history;

DROP TABLE holder_counts;
