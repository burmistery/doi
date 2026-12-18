package main

import (
	"archive/tar"
	"bytes"
	"os"
	"path/filepath"
	"testing"
)

func TestParseDockerfile(t *testing.T) {
	text := `# comment
FROM nginx:alpine
ENV A=1 \
    B="two words"
RUN echo "$A" && \
    echo done
`
	instructions, err := parseDockerfile(text)
	if err != nil {
		t.Fatal(err)
	}
	if len(instructions) != 3 {
		t.Fatalf("got %d instructions: %#v", len(instructions), instructions)
	}
	if instructions[0].Op != "FROM" || instructions[0].Line != 2 {
		t.Fatalf("FROM: %#v", instructions[0])
	}
	if instructions[1].Op != "ENV" || instructions[1].Args != `A=1 B="two words"` {
		t.Fatalf("ENV: %#v", instructions[1])
	}
	if instructions[2].Op != "RUN" || instructions[2].Args != `echo "$A" && echo done` {
		t.Fatalf("RUN: %#v", instructions[2])
	}
}

func TestValidateInstructionsRejectsUnsupported(t *testing.T) {
	instructions, err := parseDockerfile("FROM nginx:alpine\nHEALTHCHECK CMD true\n")
	if err != nil {
		t.Fatal(err)
	}
	if err := validateInstructions(instructions); err == nil {
		t.Fatal("HEALTHCHECK must be rejected")
	}
	instructions, _ = parseDockerfile("ENV A=1\nFROM nginx:alpine\n")
	if err := validateInstructions(instructions); err == nil {
		t.Fatal("FROM must be first")
	}
	instructions, _ = parseDockerfile("FROM nginx:alpine\nCOPY a /b\n")
	if err := validateInstructions(instructions); err != nil {
		t.Fatalf("supported Dockerfile rejected: %v", err)
	}
}

func TestExpandBuildVars(t *testing.T) {
	vars := map[string]string{"A": "1", "B": "two"}
	cases := map[string]string{
		"$A":              "1",
		"${B}":            "two",
		"x-$A-${B}":       "x-1-two",
		"$MISSING":        "",
		"${MISSING:-def}": "def",
		"$":               "$",
	}
	for input, want := range cases {
		if got := expandBuildVars(input, vars); got != want {
			t.Errorf("%q -> %q, want %q", input, got, want)
		}
	}
}

func TestApplyEnvLabelAndArg(t *testing.T) {
	state := &buildState{env: map[string]string{}, args: map[string]string{}, labels: map[string]string{}}
	if err := applyArg("BASE=nginx:alpine", state); err != nil {
		t.Fatal(err)
	}
	if err := applyEnv(`A=1 B="two words"`, state); err != nil {
		t.Fatal(err)
	}
	if err := applyEnv("C three words", state); err != nil {
		t.Fatal(err)
	}
	if state.env["A"] != "1" || state.env["B"] != "two words" || state.env["C"] != "three words" {
		t.Fatalf("env = %#v", state.env)
	}
	if err := applyLabel(`app=$BASE tier="web"`, state); err != nil {
		t.Fatal(err)
	}
	if state.labels["app"] != "nginx:alpine" || state.labels["tier"] != "web" {
		t.Fatalf("labels = %#v", state.labels)
	}
	// buildargs перекрывают default ARG
	state.args["BASE"] = "custom"
	if err := applyArg("BASE=nginx:alpine", state); err != nil {
		t.Fatal(err)
	}
	if state.args["BASE"] != "custom" {
		t.Fatalf("buildarg overridden: %#v", state.args)
	}
}

func TestExtractBuildContext(t *testing.T) {
	var buffer bytes.Buffer
	tw := tar.NewWriter(&buffer)
	add := func(name string, data []byte) {
		_ = tw.WriteHeader(&tar.Header{Name: name, Mode: 0o644, Size: int64(len(data))})
		_, _ = tw.Write(data)
	}
	add("Dockerfile", []byte("FROM nginx:alpine\n"))
	add("site/index.html", []byte("<h1>hi</h1>"))
	_ = tw.Close()
	dest := t.TempDir()
	if err := extractBuildContext(bytes.NewReader(buffer.Bytes()), dest); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(dest, "site", "index.html"))
	if err != nil || string(data) != "<h1>hi</h1>" {
		t.Fatalf("extracted file: %q, %v", data, err)
	}
	// путь вне контекста должен отвергаться
	var bad bytes.Buffer
	btw := tar.NewWriter(&bad)
	_ = btw.WriteHeader(&tar.Header{Name: "../evil", Mode: 0o644, Size: 1})
	_, _ = btw.Write([]byte("x"))
	_ = btw.Close()
	if err := extractBuildContext(bytes.NewReader(bad.Bytes()), t.TempDir()); err == nil {
		t.Fatal("path traversal must be rejected")
	}
}

func TestParseCmdInstruction(t *testing.T) {
	state := &buildState{env: map[string]string{"NAME": "world"}, args: map[string]string{}}
	cmd, err := parseCmdInstruction(`["echo", "hi"]`, state)
	if err != nil || len(cmd) != 2 || cmd[0] != "echo" {
		t.Fatalf("exec form: %#v %v", cmd, err)
	}
	cmd, err = parseCmdInstruction(`echo $NAME`, state)
	if err != nil || len(cmd) != 3 || cmd[2] != "echo world" {
		t.Fatalf("shell form: %#v %v", cmd, err)
	}
}
