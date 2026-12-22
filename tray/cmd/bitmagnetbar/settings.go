package main

import (
	"encoding/json"
	"os"
	"path/filepath"
)

type Settings struct {
	AutoStartService bool `json:"autoStartService"`
}

func settingsPath(dataDir string) string {
	return filepath.Join(dataDir, "settings.json")
}

func loadSettings(dataDir string) Settings {
	data, err := os.ReadFile(settingsPath(dataDir))
	if err != nil {
		return Settings{}
	}
	var s Settings
	if err := json.Unmarshal(data, &s); err != nil {
		return Settings{}
	}
	return s
}

func saveSettings(dataDir string, s Settings) error {
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return err
	}
	data, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')

	target := settingsPath(dataDir)
	tmp := target + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, target)
}
