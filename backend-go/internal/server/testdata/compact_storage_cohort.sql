-- 200 rotating monthly players and 100 bootstrapped dormant saves.
-- Use the compact receipt shapes and kept tables, with 4 credited syncs and
-- 50 paid welcomes per active day. This is a storage model, not a load test.
CREATE TEMP TABLE cohort_players ON COMMIT DROP AS
SELECT id AS garden_id, owner_id, md5(owner_id::text || ':device')::uuid AS device_id,
       row_number() OVER (ORDER BY owner_id) - 1 AS ordinal
FROM gardens ORDER BY owner_id LIMIT 200;

-- Add mature and growing copies to the seeded starter owned by each player.
INSERT INTO owned_plants (id,owner_id,species_id,variant_id,growth_profile_id,growth_profile_version,
                          behaviour_profile_id,behaviour_profile_version,attraction_profile_id,attraction_profile_version,
                          growth_micro_units,acquisition_source,acquisition_reference,clearance_radius)
SELECT md5(p.owner_id::text||v.n||':plant')::uuid,p.owner_id,s.species_id,s.variant_id,s.growth_profile_id,
       s.growth_profile_version,s.behaviour_profile_id,s.behaviour_profile_version,
       s.attraction_profile_id,s.attraction_profile_version,
       CASE WHEN v.n<=6 THEN gp.maximum_growth_micro_units ELSE gp.maximum_growth_micro_units/3 END,
       'storage-test',v.n::text,s.clearance_radius
FROM cohort_players p JOIN owned_plants s ON s.owner_id=p.owner_id
JOIN growth_profiles gp ON (gp.id,gp.version)=(s.growth_profile_id,s.growth_profile_version)
CROSS JOIN generate_series(1,12) v(n);

INSERT INTO garden_placements(plant_id,owner_id,garden_id,x,y,rotation_degrees)
SELECT md5(p.owner_id::text||v.n||':plant')::uuid,p.owner_id,p.garden_id,1+mod(v.n-1,4)*2,1+((v.n-1)/4)*2,0
FROM cohort_players p CROSS JOIN generate_series(1,12) v(n);

CREATE TEMP TABLE cohort_days ON COMMIT DROP AS
SELECT p.*, CURRENT_DATE - d.age AS day
FROM cohort_players p CROSS JOIN generate_series(0,current_setting('forest.cohort_days')::int-1) d(age)
WHERE mod(p.ordinal+d.age*37,200)<current_setting('forest.cohort_daily_players')::int;

INSERT INTO activity_devices(id,owner_id,installation_id,enrolled_at,baseline_at,baseline_observed_at,baseline_date,baseline_steps)
SELECT device_id,owner_id,md5(owner_id::text || ':installation')::uuid,MIN(day),MIN(day),MIN(day),MIN(day),0
FROM cohort_days GROUP BY owner_id,device_id;

INSERT INTO activity_days(owner_id,game_date,game_timezone,bucket_start,bucket_end,device_id,rule_version,
                          baseline_steps,baseline_credit_steps,observed_steps,observed_at,is_available,credited_steps)
SELECT owner_id,day,'UTC',day,day+1,device_id,'development-neutral-v1',0,0,8000,day+interval '19 hours',true,8000
FROM cohort_days;

INSERT INTO activity_metric_days(owner_id,game_date,metric,device_id,rule_version,baseline,baseline_credit,credited,observed,observed_at)
SELECT owner_id,day,m.name,device_id,'development-neutral-v1',0,0,m.quantity,m.quantity,day+interval '19 hours'
FROM cohort_days CROSS JOIN (VALUES ('walking_running_distance_km',6200),('active_energy_kcal',620),('flights_climbed',12)) m(name,quantity);

INSERT INTO activity_growth_days(owner_id,game_date,rule_version,awarded,skill_bonus)
SELECT owner_id,day,'development-neutral-v1',84000000,4000000 FROM cohort_days;

INSERT INTO activity_workouts(owner_id,workout_id,accepted_at,payload,outcome)
SELECT owner_id,id,day+interval '18 hours',jsonb_build_object('workoutId',id,'activityType',37,
       'startAt',day+interval '17 hours','endAt',day+interval '17 hours 20 minutes','durationSeconds',1200,
       'segments',jsonb_build_array(jsonb_build_object('startAt',day+interval '17 hours','endAt',day+interval '17 hours 20 minutes'))),'credited'
FROM cohort_days CROSS JOIN LATERAL (SELECT md5(owner_id::text||day::text||':workout')::uuid AS id) w
WHERE mod(extract(day FROM day)::int,3)=0;

CREATE TEMP TABLE cohort_syncs ON COMMIT DROP AS
SELECT d.*, a.number, day+make_interval(hours=>9+2*a.number) AS accepted_at,
       md5(owner_id::text||day::text||a.number||':sync')::uuid AS request_id,
       md5(owner_id::text||day::text||a.number||':credit')::uuid AS credit_id,
       md5(owner_id::text||day::text||a.number||':growth-event')::uuid AS event_id,
       md5(owner_id::text||day::text||a.number||':recap')::uuid AS recap_id
FROM cohort_days d CROSS JOIN generate_series(1,4) a(number);

INSERT INTO api_requests(user_id,request_id,operation,payload_hash,completion,created_at,recovery_version)
SELECT owner_id,request_id,'activity_sync',repeat(md5(request_id::text),2),
       jsonb_build_object('version',1,'outcome',jsonb_build_object('requestId',request_id,
           'acceptedAt',accepted_at,'gardenId',garden_id,'recapId',recap_id,'gardenStateVersion',day-CURRENT_DATE+366)),
       accepted_at,1 FROM cohort_syncs;

INSERT INTO activity_credits(id,owner_id,game_date,device_id,request_id,rule_version,start_steps,end_steps,water_steps,accepted_at,metric_quantities)
SELECT credit_id,owner_id,day,device_id,request_id,'development-neutral-v1',(number-1)*2000,
       number*2000,2000,accepted_at,'{"flights_climbed":"3","walking_running_distance_km":"1.55"}'
FROM cohort_syncs;

INSERT INTO reward_events(id,owner_id,request_id,accepted_at,payload)
SELECT event_id,owner_id,request_id,accepted_at,
       jsonb_build_object('compacted',1,'kind','activity_growth','creditIds',jsonb_build_array(credit_id))
FROM cohort_syncs;

INSERT INTO reward_recaps(id,owner_id,event_id,created_at,acknowledged_at,payload)
SELECT recap_id,owner_id,event_id,accepted_at,
       CASE WHEN NOT pending THEN accepted_at END,
       CASE WHEN NOT pending THEN jsonb_build_object('compacted',1,'eventId',event_id) ELSE
         jsonb_build_object('kind','activity_growth','activitySummaryVersion',1,'creditIds',jsonb_build_array(credit_id),
           'activityDays',jsonb_build_array(jsonb_build_object('gameDate',day,'newlyEligibleSteps',2000,'waterSteps',2000,'creditedSteps',number*2000)),
           'plants',(SELECT jsonb_agg(jsonb_build_object('plantId',md5(owner_id::text||v.n||':plant')::uuid,
                 'beforeGrowthMicroUnits','10000000','afterGrowthMicroUnits','12000000','awardedGrowthMicroUnits','2000000','beforeStage','sprout',
                 'afterStage','sprout','skillBonusGrowthMicroUnits','0')) FROM generate_series(1,12) v(n))) END
FROM cohort_syncs CROSS JOIN LATERAL (SELECT number=4 AND (day>=CURRENT_DATE-7 OR mod(ordinal,20)=0) AS pending) visibility;

INSERT INTO visitor_day_summaries(garden_id,day,rule_version,kind,microseconds,generated,discarded,visits,tokens)
SELECT garden_id,day,'development-visitors-v1','compact_active_welcome',0,'{}','{}',50,100 FROM cohort_days;

INSERT INTO visitor_day_summaries(garden_id,day,rule_version,kind,microseconds,generated,discarded,visits,tokens)
SELECT garden_id,day,'development-visitors-v1','compact_offline_claim',0,'{}','{}',5,10 FROM cohort_days;

INSERT INTO api_requests(user_id,request_id,operation,payload_hash,completion,created_at,recovery_version)
SELECT owner_id,c.request_id,'visitor_claim',repeat(md5(c.request_id::text),2),
       jsonb_build_object('version',1,'outcome',jsonb_build_object('requestId',c.request_id,'eventId',c.event_id,'visits','5','tokens','10')),
       day+interval '17 hours',1
FROM cohort_days CROSS JOIN LATERAL (SELECT md5(owner_id::text||day::text||':claim')::uuid AS request_id,
       md5(owner_id::text||day::text||':claim-event')::uuid AS event_id) c;

INSERT INTO api_requests(user_id,request_id,operation,payload_hash,completion,created_at,recovery_version,visitor_source_id)
SELECT owner_id,w.request_id,'visitor_welcome',repeat(md5(w.request_id::text),2),
       jsonb_build_object('version',1,'outcome',jsonb_build_object('requestId',w.request_id,'eventId',w.event_id,'visits','1','tokens','2')),
       day+interval '16 hours'+v.n*interval '30 seconds',1,w.source_id
FROM cohort_days CROSS JOIN generate_series(1,50) v(n)
CROSS JOIN LATERAL (SELECT md5(owner_id::text||day::text||v.n||':welcome')::uuid AS request_id,
       md5(owner_id::text||day::text||v.n||':visitor-event')::uuid AS event_id,
       md5(owner_id::text||day::text||v.n||':opportunity')::uuid AS source_id) w;

-- Maintain one week of settled, closed opportunities pending normal retention.
INSERT INTO visitor_sessions(id,owner_id,garden_id,installation_id,started_at,lease_expires_at,ended_at,arrival_protocol)
SELECT md5(d.owner_id::text||d.day::text||':session')::uuid,d.owner_id,d.garden_id,a.installation_id,
       d.day+interval '16 hours',d.day+interval '17 hours',d.day+interval '16 hours 30 minutes',2
FROM cohort_days d JOIN activity_devices a ON a.id=d.device_id WHERE d.day>=CURRENT_DATE-7;

INSERT INTO visitor_opportunities(id,garden_id,session_id,context_id,slot,issued_at,expires_at,rule_version,tokens,status,result)
SELECT r.visitor_source_id,g.id,s.id,v.context_id,extract(epoch FROM r.created_at)::bigint/30,r.created_at,
       r.created_at+interval '12 seconds','development-visitors-v1',2,'welcomed',r.completion->'outcome'
FROM api_requests r JOIN gardens g ON g.owner_id=r.user_id JOIN garden_visitor_state v ON v.garden_id=g.id
JOIN visitor_sessions s ON s.owner_id=r.user_id AND s.started_at::date=r.created_at::date
WHERE r.visitor_source_id IS NOT NULL;

INSERT INTO api_requests(user_id,request_id,operation,payload_hash,response,completion,created_at,recovery_version,response_expires_at)
SELECT owner_id,k.id,'garden_edits',repeat(md5(k.id::text),2),
       CASE WHEN day>=CURRENT_DATE-7 THEN jsonb_build_object('requestId',k.id,'gardenId',garden_id,'layoutVersion',d.ordinal+1) END,
       jsonb_build_object('version',1,'outcome',jsonb_build_object('requestId',k.id,'gardenId',garden_id)),
       day+interval '19 hours',1,day+interval '7 days 19 hours'
FROM cohort_days d CROSS JOIN LATERAL (SELECT md5(owner_id::text||day::text||':edit')::uuid AS id) k
WHERE mod(extract(day FROM day)::int,4)=0;
