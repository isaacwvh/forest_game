package server

import (
	"context"
	"fmt"
	"os"
	"strconv"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Measure physically allocated PostgreSQL bytes for a fixed synthetic cohort.
// The player-day and recovery tests separately exercise the actual HTTP writers.
func TestCompactStorageCohortBudget(t *testing.T) {
	if os.Getenv("FOREST_GO_STORAGE_COHORT") != "1" {
		t.Skip("set FOREST_GO_STORAGE_COHORT=1 to populate disposable capacity databases")
	}
	fixture, err := os.ReadFile("testdata/compact_storage_cohort.sql")
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	for _, scenario := range []struct{ days, dailyPlayers int }{{35, 25}, {90, 25}, {365, 25}, {90, 50}} {
		t.Run(fmt.Sprintf("%dd_%dDAU", scenario.days, scenario.dailyPlayers), func(t *testing.T) {
			pool := localDatabase(t)
			fresh := databaseSize(t, pool)
			g := newCompactTestGame(t, true, pool)
			dev, err := DevelopmentVerifier("test", "compact-storage-test-signing-key")
			if err != nil {
				t.Fatal(err)
			}
			for i := range 300 {
				g.token, err = dev.IssueDevelopmentToken(fmt.Sprintf("storage-cohort-%03d", i))
				if err != nil {
					t.Fatal(err)
				}
				g.call(t, "POST", "/v1/accounts/bootstrap", map[string]string{"requestId": uuid.NewString(), "gameTimezone": "UTC"}, 200)
			}
			err = pgx.BeginFunc(ctx, pool, func(tx pgx.Tx) error {
				if _, err := tx.Exec(ctx, `SELECT set_config('forest.cohort_days',$1,true),set_config('forest.cohort_daily_players',$2,true)`,
					strconv.Itoa(scenario.days), strconv.Itoa(scenario.dailyPlayers)); err != nil {
					return err
				}
				_, err := tx.Exec(ctx, string(fixture))
				return err
			})
			if err != nil {
				t.Fatal(err)
			}
			if _, err := pool.Exec(ctx, "VACUUM (ANALYZE)"); err != nil {
				t.Fatal(err)
			}
			total := databaseSize(t, pool)
			var welcomes, outcomes int64
			if err := pool.QueryRow(ctx, `SELECT count(visitor_source_id), count(*) FILTER (WHERE operation='activity_sync') FROM api_requests`).
				Scan(&welcomes, &outcomes); err != nil {
				t.Fatal(err)
			}
			if welcomes != int64(scenario.days*scenario.dailyPlayers*50) || outcomes != int64(scenario.days*scenario.dailyPlayers*4) {
				t.Fatalf("unexpected modeled volumes: %d welcomes, %d syncs", welcomes, outcomes)
			}
			// Substitute a conservative allowance for hosted platform/catalogue
			// bytes. The cohort delta also includes the 100 dormant saves.
			project := total - fresh + 50_000_000
			t.Logf("allocated=%d bytes, empty seeded=%d bytes, modeled hosted=%d bytes, welcomes=%d, syncs=%d",
				total, fresh, project, welcomes, outcomes)
			if scenario.dailyPlayers == 25 && project > 400_000_000 {
				t.Fatalf("base cohort exceeds the 400 MB operating budget: %d bytes", project)
			}
		})
	}
}

func databaseSize(t *testing.T, pool *pgxpool.Pool) int64 {
	t.Helper()
	var bytes int64
	if err := pool.QueryRow(context.Background(), "SELECT pg_database_size(current_database())").Scan(&bytes); err != nil {
		t.Fatal(err)
	}
	return bytes
}
