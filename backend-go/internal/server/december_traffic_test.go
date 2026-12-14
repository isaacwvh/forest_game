package server

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"slices"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"
)

type replayTraffic struct {
	requests, bodyBytes, postgresBytes int64
	latencies                          []time.Duration
}

// Match the affected routes in the 711-request December 13 window. Keep the
// garden, action outcomes and pace identical across the two protocol modes.
func TestDecemberTrafficReplay(t *testing.T) {
	if os.Getenv("FOREST_GO_DECEMBER_REPLAY") != "1" {
		t.Skip("set FOREST_GO_DECEMBER_REPLAY=1 to measure the December request mix")
	}
	for _, optimized := range []bool{false, true} {
		t.Run(fmt.Sprintf("optimized=%t", optimized), func(t *testing.T) {
			replayDecemberTraffic(t, optimized)
		})
	}
}

func replayDecemberTraffic(t *testing.T, optimized bool) {
	t.Helper()
	ctx := context.Background()
	fixture := localDatabase(t)
	var downstream atomic.Int64
	pool := playerDayPool(t, fixture, 1, &downstream)
	dev, err := DevelopmentVerifier("test", "december-replay-local-signing-key")
	if err != nil {
		t.Fatal(err)
	}
	token, err := dev.IssueDevelopmentToken("december-replay")
	if err != nil {
		t.Fatal(err)
	}
	at := time.Now().UTC().Truncate(time.Second)
	var replayClock atomic.Int64
	replayClock.Store(at.Unix())
	advance := func(elapsed time.Duration) {
		at = at.Add(elapsed)
		replayClock.Store(at.Unix())
	}
	zone, err := time.LoadLocation("Asia/Singapore")
	if err != nil {
		t.Fatal(err)
	}
	local := at.In(zone)
	if local.Hour() == 23 && local.Minute() >= 46 {
		zone = time.UTC
	}
	api := httptest.NewServer((&Server{Pool: pool, Auth: dev, Environment: "test", CompactStorage: true,
		visitorClock: func() time.Time { return time.Unix(replayClock.Load(), 0).UTC() }}).Handler())
	defer api.Close()

	buckets := map[string]*replayTraffic{}
	call := func(bucket, method, path string, input any) map[string]any {
		t.Helper()
		var body io.Reader
		if input != nil {
			encoded, err := json.Marshal(input)
			if err != nil {
				t.Fatal(err)
			}
			body = bytes.NewReader(encoded)
		}
		req, err := http.NewRequest(method, api.URL+path, body)
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Forest-Recovery", "1")
		begin := downstream.Load()
		started := time.Now()
		res, err := api.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		response, err := io.ReadAll(res.Body)
		if err != nil {
			t.Fatal(err)
		}
		if res.StatusCode != 200 {
			t.Fatalf("%s %s: %d %s", method, path, res.StatusCode, response)
		}
		if bucket != "" {
			if buckets[bucket] == nil {
				buckets[bucket] = &replayTraffic{}
			}
			sample := buckets[bucket]
			sample.requests++
			sample.bodyBytes += int64(len(response))
			sample.postgresBytes += downstream.Load() - begin
			sample.latencies = append(sample.latencies, time.Since(started))
		}
		var result map[string]any
		if err := json.Unmarshal(response, &result); err != nil {
			t.Fatal(err)
		}
		return result
	}
	account := call("", "POST", "/v1/accounts/bootstrap", map[string]any{
		"requestId": uuid.New(), "gameTimezone": zone.String(),
	})
	garden := account["gardenId"].(string)
	owner := account["profile"].(map[string]any)["userId"].(string)
	for i := range 44 {
		plant := addResalablePlant(t, fixture, owner, 500_000_000)
		if i < 22 {
			if _, err := fixture.Exec(ctx, `INSERT INTO garden_placements
				(plant_id,owner_id,garden_id,x,y,rotation_degrees) VALUES($1,$2,$3,$4,$5,0)`,
				plant, owner, garden, 1+i%5, 1+i/5); err != nil {
				t.Fatal(err)
			}
		}
	}

	const snapshotPath = "/v1/me/garden/snapshot"
	const matchingCatalog = snapshotPath + "?catalogVersion=development-woodland-v2"
	initial := call("", "GET", matchingCatalog, nil)
	freshness := initial["garden"].(map[string]any)["freshness"].(string)
	installation := uuid.New()
	enrolled := call("", "POST", "/v1/activity/enrolments", map[string]any{
		"requestId": uuid.New(), "installationId": installation, "observedAt": at, "steps": 1000,
	})
	device := enrolled["device"].(map[string]any)["deviceId"]
	for range 8 {
		reconnectPath := snapshotPath
		if optimized {
			reconnectPath = matchingCatalog
		}
		value := call("reconnect", "GET", reconnectPath, nil)
		if (value["catalogue"] == nil) != optimized {
			t.Fatal("unexpected reconnect catalogue")
		}
	}
	steps := 1000
	for i := range 13 {
		advance(time.Minute)
		grew := i < 3
		if grew {
			steps += 250
		}
		path := "/v1/activity/sync?receipt=compact"
		if optimized {
			path += "&gardenBase=" + url.QueryEscape(freshness)
		}
		result := call("activity", "POST", path, map[string]any{
			"requestId": uuid.New(), "deviceId": device, "installationId": installation, "observedAt": at,
			"days": []map[string]any{{"gameDate": at.In(zone).Format(time.DateOnly), "steps": steps}},
		})
		if grew && optimized {
			delta, ok := result["gardenDelta"].(map[string]any)
			if !ok || delta["baseFreshness"] != freshness {
				t.Fatalf("expected a usable activity delta, got %v", result)
			}
			value := call("", "GET", matchingCatalog, nil)["garden"].(map[string]any)
			changes := delta["garden"].(map[string]any)
			if value["freshness"] != changes["freshness"] || value["stateVersion"] != changes["stateVersion"] ||
				value["totalAttractionMicroUnits"] != changes["totalAttractionMicroUnits"] {
				t.Fatal("delta metadata differs from full garden")
			}
			freshness = changes["freshness"].(string)
		}
		if i < 5 && (!optimized || !grew) {
			path := matchingCatalog
			if optimized {
				path += "&ifCurrent=" + url.QueryEscape(freshness)
			}
			value := call("activity", "GET", path, nil)
			if optimized && value["unchanged"] != true {
				t.Fatalf("expected unchanged garden, got %v", value)
			}
		}
	}

	// Seed a deterministic, immediately usable opportunity for each observed tap.
	// The actual start, lease, wallet, settlement, and reward handlers run normally.
	if _, err := fixture.Exec(ctx, "DELETE FROM garden_visitor_state WHERE garden_id=$1", garden); err != nil {
		t.Fatal(err)
	}
	seedHotContext(t, fixture, garden, visitorFraction{"0", "1"})
	if _, err := fixture.Exec(ctx, "UPDATE garden_visitor_state SET settled_at=$2 WHERE garden_id=$1", garden, at); err != nil {
		t.Fatal(err)
	}
	suffix := ""
	if optimized {
		suffix = "?view=compact"
	}
	visitor := func(method, path string, body any) map[string]any {
		return call("visitor", method, "/v1/me/"+path+suffix, body)
	}
	initialVisitors := visitor("GET", "visitors", nil)
	if (initialVisitors["sources"] == nil) != optimized {
		t.Fatal("compact visitors should omit the sources list")
	}
	sequence := 0
	control := func(path string, start bool) map[string]any {
		input := map[string]any{"requestId": uuid.New(), "installationId": installation,
			"expectedControlSequence": sequence, "controlProtocol": 1}
		if start {
			input["arrivalProtocol"] = 2
		}
		output := visitor("POST", path, input)
		sequence++
		return output
	}
	for i := range 64 {
		advance(2 * time.Minute)
		if !optimized {
			visitor("GET", "visitors", nil)
		}
		if i < 8 {
			visitor("GET", "visitors", nil)
		}
		summary := control("visitor-sessions", true)
		session := summary["session"].(map[string]any)["sessionId"].(string)
		if i < 54 {
			id := uuid.NewString()
			if _, err := fixture.Exec(ctx, `INSERT INTO visitor_opportunities
				(id,garden_id,session_id,context_id,slot,issued_at,expires_at,rule_version,tokens,status)
				VALUES($1,$2,$3,$4,$5,$6,$7,$8,1,'issued')`, id, garden, session,
				summary["contextId"], at.Unix()/30+10000, at, at.Add(20*time.Second), summary["ruleVersion"]); err != nil {
				t.Fatal(err)
			}
			reward := visitor("POST", "visitor-opportunities/"+id+"/welcome", map[string]any{"requestId": uuid.New()})
			if reward["visits"] != "1" || reward["tokens"] != "1" {
				t.Fatalf("unexpected welcome receipt: %v", reward)
			}
		}
		if i < 6 {
			advance(10 * time.Second)
			control("visitor-sessions/"+session+"/heartbeat", false)
		}
		if !optimized {
			visitor("GET", "visitors", nil)
		}
		control("visitor-sessions/"+session+"/end", false)
		if i%8 == 7 {
			visitor("POST", "stored-visits/claim", map[string]any{"requestId": uuid.New()})
		}
	}
	final := call("", "GET", "/v1/me/visitors"+suffix, nil)
	if final["hostedActive"] != "54" {
		t.Fatal(final)
	}
	counts := map[string]int64{"reconnect": 8, "activity": 18, "visitor": 333}
	if optimized {
		counts["activity"] = 15
		counts["visitor"] = 205
	}
	for _, name := range []string{"reconnect", "activity", "visitor"} {
		value := buckets[name]
		if value.requests != counts[name] {
			t.Fatalf("%s: expected %d requests, got %d", name, counts[name], value.requests)
		}
		slices.Sort(value.latencies)
		t.Logf("traffic %s requests=%d body=%d postgres=%d p95ms=%.2f",
			name, value.requests, value.bodyBytes, value.postgresBytes, percentile(value.latencies, .95))
	}
}
