package config

import "testing"

func TestExampleConfigLoads(t *testing.T) {
	if _, err := Load("../config.example.json"); err != nil {
		t.Fatal(err)
	}
}
