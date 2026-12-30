package cmd

import "testing"

func TestDemoControlPlane(t *testing.T) {
	for _, tc := range []struct {
		name               string
		g                  globalOpts
		databaseURL, etURL string
		want               string // "" = read the database directly
	}{
		{name: "nothing named: the compose stack", want: "http://localhost:4400"},
		{name: "--db is the user's own database", g: globalOpts{db: "postgres://x/y"}},
		{name: "DATABASE_URL is the user's own database", databaseURL: "postgres://x/y"},
		{name: "ETER_URL wins over DATABASE_URL", databaseURL: "postgres://x/y", etURL: "http://o:1", want: "http://o:1"},
		{name: "--url wins over ETER_URL", g: globalOpts{url: "http://f:2"}, etURL: "http://o:1", want: "http://f:2"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("DATABASE_URL", tc.databaseURL)
			t.Setenv("ETER_URL", tc.etURL)
			t.Setenv("ETER_DEMO_ORCH_PORT", "")
			url, _, ok := demoControlPlane(&tc.g)
			if url != tc.want || ok != (tc.want != "") {
				t.Errorf("got %q, %v; want %q", url, ok, tc.want)
			}
		})
	}
}
