BEGIN;
INSERT INTO users(handle,role) VALUES ('reviewadmin','admin'),('reviewplayer','competitor');
INSERT INTO sessions(sid,user_id,expires_at,user_agent)
SELECT gen_random_uuid(),id,now()+interval '1 hour','local review' FROM users WHERE handle LIKE 'review%';
INSERT INTO seasons(game_id,number,name,slug,engine_digest,submissions_open_at,submissions_close_at)
SELECT id,1,slug||' review',slug||'-review',active_engine_digest,now()-interval '1 hour',now()+interval '1 day'
FROM games WHERE slug IN ('ants','slam');
INSERT INTO models(owner_id,game_id,name)
SELECT u.id,g.id,g.slug||' model' FROM users u CROSS JOIN games g WHERE u.handle='reviewplayer';
INSERT INTO model_versions(model_id,game_id,season_id,version,status,weight_class,weights_hash,manifest_hash,orion_version)
SELECT m.id,m.game_id,s.id,1,'active','nano','sha256:'||m.id,'sha256:fixture','1.12.0'
FROM models m JOIN seasons s ON s.game_id=m.game_id WHERE s.number=1;
INSERT INTO season_maps(season_id,map_id,players,rows,cols,digest,board,enabled,added_by)
SELECT s.id,'test-board',2,24,24,'sha256:fixture','{"id":"test-board"}',false,u.id
FROM seasons s CROSS JOIN users u WHERE u.handle='reviewadmin';
INSERT INTO matches(game_id,season_id,engine_digest,seed,season_map_id,seat_count,ladders,status,played_at,rated_at,rated_seq,listed,turns)
SELECT s.game_id,s.id,s.engine_digest,789,b.id,2,'{open}','rated',now(),now(),1,true,10
FROM seasons s JOIN season_maps b ON s.id=b.season_id;
INSERT INTO match_seats(match_id,seat,version_id,weights_hash,manifest_hash,rank,score,strikes)
SELECT m.id,0,v.id,v.weights_hash,v.manifest_hash,1,3,0 FROM matches m JOIN model_versions v ON m.season_id=v.season_id;
INSERT INTO notifications(user_id,category,kind,subject,match_id,dedupe_key)
SELECT u.id,'matches','result',g.slug||' result',m.id,'review:'||g.slug
FROM games g JOIN matches m ON m.game_id=g.id CROSS JOIN users u
WHERE u.handle='reviewplayer' ON CONFLICT DO NOTHING;
COMMIT;
