package server

import (
	"context"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

type compactTestGame struct {
	pool  *pgxpool.Pool
	api   *httptest.Server
	token string
	clock *atomic.Int64
}

func (g compactTestGame) now() time.Time {
	return time.Unix(g.clock.Load(), 0).UTC()
}

func newCompactTestGame(t *testing.T, compact bool, pool *pgxpool.Pool) compactTestGame {
	t.Helper()
	dev, err := DevelopmentVerifier("test", "compact-storage-test-signing-key")
	if err != nil {
		t.Fatal(err)
	}
	token, err := dev.IssueDevelopmentToken("compact-storage-test")
	if err != nil {
		t.Fatal(err)
	}
	clock := new(atomic.Int64)
	clock.Store(time.Now().Unix() + 1)
	app := &Server{Pool: pool, Auth: dev, Environment: "test", CompactStorage: compact, visitorClock: func() time.Time {
		return time.Unix(clock.Load(), 0).UTC()
	}}
	api := httptest.NewServer(app.Handler())
	t.Cleanup(api.Close)
	return compactTestGame{pool, api, token, clock}
}

func (g compactTestGame) call(t *testing.T, method, path string, body any, code int) map[string]any {
	t.Helper()
	reply, _ := testCall(t, g.api, method, path, g.token, body, gardenHeaders, code)
	return reply
}

func TestCompactStorageSyncPreservesAccountingAndReplay(t *testing.T) {
	ctx := context.Background()
	g := newCompactTestGame(t, true, localDatabase(t))
	account := g.call(t, "POST", "/v1/accounts/bootstrap", map[string]any{
		"requestId": uuid.NewString(), "gameTimezone": "UTC",
	}, 200)
	owner := account["profile"].(map[string]any)["userId"]
	plant := account["starterPlantId"]
	g.call(t, "POST", "/v1/me/garden/edits", map[string]any{
		"requestId": uuid.NewString(), "expectedLayoutVersion": 0, "catalogVersion": "development-woodland-v2",
		"actions": []map[string]any{{"action": "plant", "plantId": plant, "x": 2, "y": 2, "rotationDegrees": 0}},
	}, 200)
	installation := uuid.NewString()
	device := g.call(t, "POST", "/v1/activity/enrolments", map[string]any{
		"requestId": uuid.NewString(), "installationId": installation, "observedAt": g.now().Format(time.RFC3339Nano), "steps": 1000,
	}, 200)["device"].(map[string]any)
	if g.call(t, "GET", "/v1/me/activity", nil, 200)["compactSyncReceipts"] != true {
		t.Fatal("compact sync capability missing")
	}
	newUpload := func(at time.Time, steps int) map[string]any {
		return map[string]any{"requestId": uuid.NewString(), "installationId": installation, "deviceId": device["deviceId"],
			"observedAt": at.Format(time.RFC3339Nano), "days": []map[string]any{{"gameDate": at.Format(time.DateOnly), "steps": steps}}}
	}
	const path = "/v1/activity/sync?receipt=compact"
	g.clock.Add(2)
	upload := newUpload(g.now(), 2000)
	first := g.call(t, "POST", path, upload, 200)
	if first["garden"] != nil || first["gardenStateVersion"] == nil || first["activitySteps"] != "1000" || first["recapId"] == nil {
		t.Fatal(first)
	}
	recovered := g.call(t, "POST", path, upload, 200)["recovery"].(map[string]any)
	outcome := recovered["outcome"].(map[string]any)
	if recovered["requestId"] != upload["requestId"] || outcome["recapId"] != first["recapId"] ||
		outcome["gardenStateVersion"] != first["gardenStateVersion"] {
		t.Fatal(recovered)
	}
	upload["days"] = []map[string]any{{"gameDate": g.now().Format(time.DateOnly), "steps": 4000}}
	g.call(t, "POST", path, upload, 409)
	recaps := g.call(t, "GET", "/v1/me/reward-recaps", nil, 200)["recaps"].([]any)
	if len(recaps) != 1 || recaps[0].(map[string]any)["recapId"] != first["recapId"] {
		t.Fatal(recaps)
	}
	var awarded int64
	var traces, provenance, fullReceipts int
	var singlePayload bool
	if err := g.pool.QueryRow(ctx, `SELECT
		(SELECT sum(awarded)::bigint FROM activity_growth_days WHERE owner_id=$1),
		(SELECT count(*) FROM plant_growth_credits), (SELECT count(*) FROM growth_provenance),
		(SELECT count(*) FROM api_requests WHERE operation='activity_sync' AND response IS NOT NULL),
		(SELECT e.payload?'compacted' AND NOT (e.payload?'plants') AND r.payload?'plants'
			FROM reward_recaps r JOIN reward_events e ON e.id=r.event_id WHERE r.id=$2)`,
		owner, first["recapId"]).Scan(&awarded, &traces, &provenance, &fullReceipts, &singlePayload); err != nil {
		t.Fatal(err)
	}
	if awarded != 10_000_000 || traces != 0 || provenance != 0 || fullReceipts != 0 || !singlePayload {
		t.Fatalf("unexpected persisted activity: %d/%d/%d/%d single recap=%t", awarded, traces, provenance, fullReceipts, singlePayload)
	}
	ackPath := "/v1/reward-recaps/" + first["recapId"].(string) + "/ack"
	ack := map[string]string{"requestId": uuid.NewString()}
	g.call(t, "POST", ackPath, ack, 200)
	g.call(t, "POST", ackPath, ack, 200)
	var compacted bool
	if err := g.pool.QueryRow(ctx, "SELECT payload?'compacted' FROM reward_recaps WHERE id=$1", first["recapId"]).Scan(&compacted); err != nil || !compacted {
		t.Fatalf("acknowledged recap was not compacted: %t %v", compacted, err)
	}

	// Fixture a fully mature plant. Eligible delayed activity still counts, and
	// an upload older than the queue window cannot change its watermark.
	if _, err := g.pool.Exec(ctx, `UPDATE owned_plants SET growth_micro_units=(
		SELECT maximum_growth_micro_units FROM growth_profiles WHERE id=owned_plants.growth_profile_id
			AND version=owned_plants.growth_profile_version) WHERE owner_id=$1`, owner); err != nil {
		t.Fatal(err)
	}
	later := g.now().AddDate(0, 0, 1)
	g.clock.Store(later.AddDate(0, 0, 29).Unix())
	delayed := newUpload(later, 600)
	result := g.call(t, "POST", path, delayed, 200)
	if result["activitySteps"] != "1600" {
		t.Fatal(result)
	}
	g.clock.Store(g.now().AddDate(0, 0, 2).Unix())
	g.call(t, "POST", path, newUpload(later, 700), 422)
	g.call(t, "POST", path, delayed, 200) // committed replay is independent of upload age
	if err := g.pool.QueryRow(ctx, "SELECT sum(awarded)::bigint FROM activity_growth_days WHERE owner_id=$1", owner).Scan(&awarded); err != nil || awarded != 10_000_000 {
		t.Fatalf("growth at maturity = %d: %v", awarded, err)
	}
}

func TestCompactStorageVisitorLedgerAndSourceRecovery(t *testing.T) {
	ctx := context.Background()
	g := newCompactTestGame(t, true, localDatabase(t))
	account := g.call(t, "POST", "/v1/accounts/bootstrap", map[string]string{"requestId": uuid.NewString(), "gameTimezone": "UTC"}, 200)
	owner, garden := account["profile"].(map[string]any)["userId"].(string), account["gardenId"].(string)
	installation := uuid.NewString()
	started := g.call(t, "POST", "/v1/me/visitor-sessions", map[string]string{"requestId": uuid.NewString(), "installationId": installation}, 200)
	session := started["session"].(map[string]any)["sessionId"].(string)
	target := uuid.NewString()
	if _, err := g.pool.Exec(ctx, `INSERT INTO visitor_opportunities(id,garden_id,session_id,context_id,rule_version,slot,issued_at,expires_at,tokens,status)
		VALUES($1,$2,$3,$4,'development-visitors-v1',$5,$6,$7,3,'issued')`,
		target, garden, session, started["contextId"], g.now().Unix()/30-1, g.now().Add(-time.Second), g.now().Add(15*time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := g.pool.Exec(ctx, "UPDATE garden_visitor_state SET ever_issued=true WHERE garden_id=$1", garden); err != nil {
		t.Fatal(err)
	}
	path := "/v1/me/visitor-opportunities/" + target + "/welcome"
	request := map[string]string{"requestId": uuid.NewString()}
	paid := g.call(t, "POST", path, request, 200)
	if paid["tokens"] != "3" {
		t.Fatal(paid)
	}
	for _, retry := range []map[string]string{request, {"requestId": uuid.NewString()}} {
		reply := g.call(t, "POST", path, retry, 200)["recovery"].(map[string]any)
		if reply["outcome"].(map[string]any)["eventId"] != paid["eventId"] {
			t.Fatal(reply)
		}
	}
	if err := pgx.BeginFunc(ctx, g.pool, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `INSERT INTO visitor_storage_lots(garden_id,rule_version,visits,tokens_per_visit)
			VALUES($1,'development-visitors-v1',2,4) ON CONFLICT (garden_id,rule_version) DO UPDATE
			SET visits=excluded.visits,tokens_per_visit=excluded.tokens_per_visit`, garden); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, "UPDATE garden_visitor_state SET stored_whole=2 WHERE garden_id=$1", garden)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	const claimPath = "/v1/me/stored-visits/claim"
	claim := map[string]string{"requestId": uuid.NewString()}
	offline := g.call(t, "POST", claimPath, claim, 200)
	if offline["tokens"] != "8" || offline["visits"] != "2" {
		t.Fatal(offline)
	}
	if result := g.call(t, "POST", claimPath, claim, 200)["recovery"].(map[string]any); result["outcome"].(map[string]any)["eventId"] != offline["eventId"] {
		t.Fatal(result)
	}
	future := g.now().AddDate(0, 0, 9)
	err := pgx.BeginFunc(ctx, g.pool, func(tx pgx.Tx) error {
		_, err := maintainHistory(ctx, tx, &future)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	var events, ledger, opportunities int
	var total, offlineTotal, tokens int64
	if err := g.pool.QueryRow(ctx, `SELECT (SELECT count(*) FROM visitor_reward_events WHERE owner_id=$1),
		(SELECT count(*) FROM visitor_wallet_entries WHERE owner_id=$1),
		(SELECT count(*) FROM visitor_opportunities WHERE id=$3),
		(SELECT sum(tokens)::bigint FROM visitor_day_summaries WHERE garden_id=$2 AND kind='compact_active_welcome'),
		(SELECT sum(tokens)::bigint FROM visitor_day_summaries WHERE garden_id=$2 AND kind='compact_offline_claim'),
		(SELECT tokens FROM visitor_wallets WHERE owner_id=$1)`,
		owner, garden, target).Scan(&events, &ledger, &opportunities, &total, &offlineTotal, &tokens); err != nil {
		t.Fatal(err)
	}
	if events != 0 || ledger != 0 || opportunities != 0 || total != 3 || offlineTotal != 8 || tokens != 11 {
		t.Fatalf("events=%d ledger=%d opportunities=%d daily=%d offline=%d wallet=%d", events, ledger, opportunities, total, offlineTotal, tokens)
	}
	alias := map[string]string{"requestId": uuid.NewString()}
	if result := g.call(t, "POST", path, alias, 200)["recovery"].(map[string]any); result["outcome"].(map[string]any)["eventId"] != paid["eventId"] {
		t.Fatal(result)
	}
	g.call(t, "POST", "/v1/me/visitor-opportunities/"+uuid.NewString()+"/welcome", alias, 409)
	if wallet := g.call(t, "GET", "/v1/me/visitors", nil, 200); wallet["tokenBalance"] != "11" {
		t.Fatal(wallet)
	}
}
