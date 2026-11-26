-- These rows distinguish the different wake clocks and suppression paths.
-- The older history is still present when both candidate queries run.
INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,state,createdAt,firedAt,canceledAt,
                  assignmentId,creatorSessionKey,conditionKind,waitMode,work_item_id,obligationRef,recognitionAt)
VALUES
  ('shared-fired','holder-0','session:holder-0','Fixture',FIXTURE_AT,'fired',FIXTURE_AT-100,FIXTURE_AT-40,NULL,NULL,'holder-0',NULL,NULL,NULL,NULL,NULL),
  ('linked-fired','holder-0','session:holder-117','Fixture',FIXTURE_AT,'fired',FIXTURE_AT-100,FIXTURE_AT-30,NULL,'assignment-118','holder-117',NULL,NULL,NULL,NULL,NULL),
  ('linked-other-recipient','holder-117','session:holder-0','Fixture',FIXTURE_AT,'pending',FIXTURE_AT-20,NULL,NULL,'assignment-0','holder-0',NULL,NULL,NULL,NULL,NULL),
  ('excluded-own','holder-117','session:holder-0','Fixture',FIXTURE_AT,'pending',FIXTURE_AT-10,NULL,NULL,'assignment-0','holder-0',NULL,NULL,NULL,NULL,NULL),
  ('holder-wait','holder-2','session:holder-2','Fixture',FIXTURE_AT+10,'pending',FIXTURE_AT-20,NULL,NULL,NULL,'holder-2','fixture',NULL,NULL,NULL,NULL),
  ('premature-cancel','holder-3','session:holder-117','Fixture',FIXTURE_AT+10,'canceled',FIXTURE_AT-20,NULL,FIXTURE_AT-10,'assignment-3','holder-117',NULL,NULL,NULL,NULL,NULL),
  ('due-cancel','holder-4','session:holder-117','Fixture',FIXTURE_AT-20,'canceled',FIXTURE_AT-30,NULL,FIXTURE_AT-10,'assignment-4','holder-117',NULL,NULL,NULL,NULL,NULL),
  ('recognized-wait','holder-5','session:holder-117','Fixture',FIXTURE_AT+10,'pending',FIXTURE_AT-20,NULL,NULL,'assignment-5','holder-117','fixture',NULL,NULL,NULL,FIXTURE_AT-10),
  ('bare-item-wait','holder-6','session:holder-6','Fixture',FIXTURE_AT+10,'pending',FIXTURE_AT-20,NULL,NULL,NULL,'holder-6',NULL,'dependency','fixture-item','fixture-item',NULL),
  ('bare-item-fired','holder-6','session:holder-6','Fixture',FIXTURE_AT,'fired',FIXTURE_AT-20,FIXTURE_AT-10,NULL,NULL,'holder-6',NULL,'dependency','fixture-item','fixture-item',NULL),
  ('due-prompt','holder-7','session:holder-117','Fixture',FIXTURE_AT,'pending',FIXTURE_AT-20,NULL,NULL,'assignment-7','holder-117',NULL,NULL,NULL,NULL,NULL),
  ('current-prod','holder-8','process:tightbeam','Fixture',FIXTURE_AT,'pending',FIXTURE_AT-20,NULL,NULL,'assignment-8',NULL,NULL,NULL,NULL,'assignment-holder-prod-v1:fixture',NULL),
  ('another-prompt','holder-8','session:holder-117','Fixture',FIXTURE_AT+1,'pending',FIXTURE_AT-20,NULL,NULL,'assignment-8','holder-117',NULL,NULL,NULL,NULL,NULL);

INSERT INTO wake_activity_exclusions(wakeId) VALUES ('excluded-own');
INSERT INTO assignment_holder_prod_attempts(episodeId,assignmentId,holderKey,repeatNumber,admittedAt,wakeId)
VALUES ('assignment-holder-prod-v1:assignment-8:holder-8:'||(FIXTURE_AT-7200000),'assignment-8','holder-8',0,FIXTURE_AT-20,'current-prod'),
       ('assignment-holder-prod-v1:assignment-8:holder-8:'||(FIXTURE_AT-7200000),'assignment-8','holder-8',1,FIXTURE_AT-10,NULL);

INSERT INTO turns(sessionKey,messageId,origin,prompt,assignmentId,status,createdAt,startedAt,endedAt)
VALUES ('holder-9','fixture-running','user:fixture','Fixture',NULL,'running',FIXTURE_AT-30,FIXTURE_AT-20,NULL),
       ('holder-10','fixture-queued','user:fixture','Fixture','assignment-10','queued',FIXTURE_AT-30,NULL,NULL),
       ('holder-11','fixture-failed','user:fixture','Fixture','assignment-11','failed',FIXTURE_AT-30,FIXTURE_AT-20,FIXTURE_AT-10),
       ('holder-12','fixture-legacy','user:fixture','Fixture','assignment-12','delivered',FIXTURE_AT-30,NULL,FIXTURE_AT-10);

INSERT INTO decision_requests(id,kind,raiserId,raiserSessionKey,ownerUserId,assignmentId,actionKey,
                              raisedAt,question,options,context,status)
VALUES ('fixture-decision','operator','session:holder-13','holder-13','fixture','assignment-13',
        'fixture',FIXTURE_AT-10,'Fixture question','[]','Fixture','open');

INSERT INTO attests(id,assignmentId,kind,bySession,ts)
VALUES ('fixture-block-attest','assignment-14','cannot-proceed','holder-14',FIXTURE_AT-20);
INSERT INTO assignment_cannot_proceed(id,assignmentId,attestId,decisionRequestId,decisionWakeId,
                                      openerRef,disposerRef,reason,state,createdAt)
VALUES ('fixture-block','assignment-14','fixture-block-attest','fixture-block-decision','recognized-wait',
        'user:fixture','user:fixture','Fixture','standing',FIXTURE_AT-20);
