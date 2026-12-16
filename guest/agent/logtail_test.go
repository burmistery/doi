package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestTailLines(t *testing.T) {
	cases := []struct {
		name     string
		data     string
		maxLines int
		want     string
	}{
		{name: "пусто", data: "", maxLines: 3, want: ""},
		{name: "меньше лимита", data: "a\nb\n", maxLines: 5, want: "a\nb\n"},
		{name: "последняя строка", data: "a\nb\nc\n", maxLines: 1, want: "c\n"},
		{name: "две строки", data: "a\nb\nc\n", maxLines: 2, want: "b\nc\n"},
		{name: "без перевода в конце", data: "a\nb\nc", maxLines: 1, want: "c"},
		{name: "нулевой лимит", data: "a\n", maxLines: 0, want: ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := string(tailLines([]byte(tc.data), tc.maxLines))
			if got != tc.want {
				t.Fatalf("tailLines(%q, %d) = %q, хочу %q", tc.data, tc.maxLines, got, tc.want)
			}
		})
	}
}

func TestReadLogTailDoesNotReturnWholeHugeFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "log")
	var builder strings.Builder
	for i := 0; i < 100_000; i++ {
		builder.WriteString("строка лога с некоторым содержимым контейнера\n")
	}
	builder.WriteString("последняя строка\n")
	if err := os.WriteFile(path, []byte(builder.String()), 0o644); err != nil {
		t.Fatal(err)
	}

	got, err := readLogTail(path, 3)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSuffix(string(got), "\n"), "\n")
	if len(lines) != 3 {
		t.Fatalf("получили %d строк, хочу 3: %q", len(lines), string(got))
	}
	if lines[2] != "последняя строка" {
		t.Fatalf("последняя строка = %q", lines[2])
	}
	if len(got) > 4096 {
		t.Fatalf("хвост слишком большой: %d байт", len(got))
	}
}

func TestReadLogTailMissingFileIsEmpty(t *testing.T) {
	got, err := readLogTail(filepath.Join(t.TempDir(), "нет-файла"), 10)
	if err != nil {
		t.Fatalf("отсутствующий лог не должен быть ошибкой: %v", err)
	}
	if len(got) != 0 {
		t.Fatalf("ожидали пустой хвост, получили %q", got)
	}
}
