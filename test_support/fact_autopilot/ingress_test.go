// Loaded via go test -overlay into the pinned upstream handler test package.
package handler

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

func TestPMOFactRoundTrip(t *testing.T) {
	root := os.Getenv("PMO_TEST_ROOT")
	suite := filepath.Join(root, "test_support/fact_autopilot")
	dir := t.TempDir()
	mux := http.NewServeMux()
	agent := createWebhookTestAgent(t, "isolated Fact worker")
	for _, role := range []string{"review", "explore"} {
		data, err := os.ReadFile(filepath.Join(suite, role+".filters.json"))
		if err != nil {
			t.Fatal(err)
		}
		var rows []WebhookEventFilter
		if err := json.Unmarshal(data, &rows); err != nil {
			t.Fatal(err)
		}
		ap := createWebhookTestAutopilot(t, agent, "active", "run_only")
		trigger := createWebhookTriggerWithFilters(t, ap, rows)
		mux.HandleFunc("POST /"+role, func(w http.ResponseWriter, r *http.Request) {
			// Only replace the test URL parameter. Forward the actual HTTP body
			// and headers untouched to the real ingress, filters and DB dedupe.
			key := r.Header.Get("Idempotency-Key")
			if !factDeliveryID.MatchString(key) {
				http.Error(w, "invalid delivery key", 400)
				return
			}
			rec := httptest.NewRecorder()
			testHandler.HandleAutopilotWebhook(rec, withURLParam(r, "token", *trigger.WebhookToken))
			code, err := observeFactRun(r.Context(), rec, dir, key)
			if err != nil {
				t.Errorf("record %s delivery: %v", role, err)
				code = 500
			}
			w.WriteHeader(code)
		})
	}
	server := httptest.NewServer(mux)
	defer server.Close()
	pmoDBURL := os.Getenv("PMO_DATABASE_URL")
	if pmoDBURL == "" {
		t.Fatal("PMO_DATABASE_URL must be set")
	}
	cmd := exec.Command("mix", "test", filepath.Join(suite, "round_trip_test.exs"))
	cmd.Dir = filepath.Join(root, "apps/rinto_pmo")
	env := make([]string, 0, len(os.Environ())+4)
	for _, entry := range os.Environ() {
		if strings.HasPrefix(entry, "DATABASE_URL=") || strings.HasPrefix(entry, "RINTO_ENV_DIR=") {
			continue
		}
		env = append(env, entry)
	}
	cmd.Env = append(env,
		"DATABASE_URL="+pmoDBURL,
		"RINTO_ENV_DIR=",
		"FACT_TEST_ORIGIN="+server.URL,
		"FACT_TEST_DIR="+dir,
	)
	output, err := cmd.CombinedOutput()
	t.Logf("%s", output)
	if err != nil {
		t.Fatal(err)
	}
}

var factDeliveryID = regexp.MustCompile(`^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$`)

func observeFactRun(ctx context.Context, rec *httptest.ResponseRecorder, dir, key string) (int, error) {
	if rec.Code != 200 {
		return rec.Code, fmt.Errorf("ingress HTTP %d: %s", rec.Code, rec.Body)
	}
	var ack struct {
		Status   string `json:"status"`
		Reason   string `json:"reason"`
		Run      string `json:"run_id"`
		Delivery string `json:"delivery_id"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &ack); err != nil {
		return 500, err
	}
	var payload json.RawMessage
	code := 200
	if ack.Status == "accepted" || ack.Status == "duplicate" {
		if ack.Status == "accepted" {
			worked, err := testHandler.WebhookDeliveryWorker.ProcessNext(ctx)
			if err != nil || !worked {
				return 500, fmt.Errorf("dispatch: worked=%t, err=%v", worked, err)
			}
		}
		delivery, err := testHandler.Queries.GetWebhookDelivery(ctx, parseUUID(ack.Delivery))
		if err != nil {
			return 500, err
		}
		if delivery.Status != "dispatched" {
			return 500, fmt.Errorf("dispatch status %q", delivery.Status)
		}
		run, err := testHandler.Queries.GetAutopilotRun(ctx, parseUUID(ack.Run))
		if err != nil {
			return 500, err
		}
		if !run.TaskID.Valid {
			return 500, fmt.Errorf("run did not dispatch a task: %s", run.Status)
		}
		payload = run.TriggerPayload
		var env struct {
			Event        string `json:"event"`
			EventPayload struct {
				Payload struct {
					Change string `json:"change"`
				} `json:"payload"`
			} `json:"eventPayload"`
		}
		if err := json.Unmarshal(payload, &env); err != nil {
			return 500, err
		}
		// Lost acknowledgment *after* admission: PMO's next attempt must reuse
		// the delivery header, returning the same persisted run, not a new one.
		if ack.Status == "accepted" && ((env.Event == "fact.revision_proposed" && env.EventPayload.Payload.Change == "corrected") || env.Event == "fact.exploration_requested") {
			code = 503
		}
	}
	view := map[string]any{"status": ack.Status, "reason": ack.Reason, "run_id": ack.Run, "trigger": payload}
	data, err := json.Marshal(view)
	if err != nil {
		return 500, err
	}
	return code, os.WriteFile(filepath.Join(dir, key+".json"), data, 0600)
}
