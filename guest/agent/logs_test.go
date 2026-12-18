package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestSessionLogWriterRotationAndTail(t *testing.T) {
	oldSegment := logSegmentMaxBytes
	logSegmentMaxBytes = 4096
	defer func() { logSegmentMaxBytes = oldSegment }()
	root := t.TempDir()
	settings := LogSettings{RetentionDays: 7, MaxTotalBytes: 0}
	writer, err := newSessionLogWriter(root, "c1", settings)
	if err != nil {
		t.Fatalf("newSessionLogWriter: %v", err)
	}
	if writer.sessionID != 1 {
		t.Fatalf("ожидался сеанс 1, получен %d", writer.sessionID)
	}
	line := strings.Repeat("a", 100) + "\n"
	for i := 0; i < 1000; i++ {
		if _, err := writer.Write([]byte(line)); err != nil {
			t.Fatalf("write: %v", err)
		}
	}
	if err := writer.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	files := sessionLogFilesForContainer(root, "c1", 1)
	if len(files) < 2 {
		t.Fatalf("ожидалась ротация на несколько сегментов, получено %d", len(files))
	}
	data, err := readLogsTail(files, 5)
	if err != nil {
		t.Fatalf("readLogsTail: %v", err)
	}
	lines := strings.Split(strings.TrimSuffix(string(data), "\n"), "\n")
	if len(lines) != 5 {
		t.Fatalf("ожидалось 5 строк, получено %d: %q", len(lines), string(data))
	}
	for _, got := range lines {
		if got != strings.TrimSuffix(line, "\n") {
			t.Fatalf("неожиданная строка %q", got)
		}
	}
	all, err := readLogsTail(files, 1000)
	if err != nil {
		t.Fatalf("readLogsTail all: %v", err)
	}
	if got := strings.Count(string(all), "\n"); got != 1000 {
		t.Fatalf("ожидалось 1000 строк, получено %d", got)
	}
}

func TestSessionLogWriterTrimsToMaxTotal(t *testing.T) {
	root := t.TempDir()
	settings := LogSettings{RetentionDays: 7, MaxTotalBytes: 64 << 10}
	writer, err := newSessionLogWriter(root, "c2", settings)
	if err != nil {
		t.Fatalf("newSessionLogWriter: %v", err)
	}
	chunk := strings.Repeat("b", 10<<10)
	for i := 0; i < 30; i++ {
		if _, err := writer.Write([]byte(chunk)); err != nil {
			t.Fatalf("write: %v", err)
		}
	}
	if err := writer.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	files := sessionLogFilesForContainer(root, "c2", 1)
	total := filesSize(files)
	if total > settings.MaxTotalBytes {
		t.Fatalf("журнал не обрезан: %d > %d", total, settings.MaxTotalBytes)
	}
	if len(files) < 2 {
		t.Fatalf("ожидались сегменты ротации, получено %d", len(files))
	}
}

func TestLogSessionsMetadataAndInterrupted(t *testing.T) {
	root := t.TempDir()
	start1 := time.Now().Add(-time.Hour).UTC().Format(time.RFC3339Nano)
	start2 := time.Now().Add(-time.Minute).UTC().Format(time.RFC3339Nano)
	if err := writeSessionStart(root, "c3", 1, start1); err != nil {
		t.Fatalf("writeSessionStart: %v", err)
	}
	if err := writeSessionStart(root, "c3", 2, start2); err != nil {
		t.Fatalf("writeSessionStart: %v", err)
	}
	if err := os.MkdirAll(sessionsDir(root, "c3"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(sessionBaseLogPath(sessionsDir(root, "c3"), 1), []byte("one\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := finishLogSessionAt(root, "c3", 1, time.Now().Add(-30*time.Minute).UTC().Format(time.RFC3339Nano), 7); err != nil {
		t.Fatalf("finishLogSessionAt: %v", err)
	}
	sessions, err := listLogSessions(root, "c3", true)
	if err != nil {
		t.Fatalf("listLogSessions: %v", err)
	}
	if len(sessions) != 2 {
		t.Fatalf("ожидалось 2 сеанса, получено %d", len(sessions))
	}
	if sessions[0].ID != 2 || !sessions[0].Running {
		t.Fatalf("активный сеанс должен быть первым и running: %+v", sessions[0])
	}
	if sessions[1].ID != 1 || sessions[1].ExitCode == nil || *sessions[1].ExitCode != 7 || sessions[1].DurationMs <= 0 || sessions[1].LogBytes != 4 {
		t.Fatalf("неверные метаданные завершённого сеанса: %+v", sessions[1])
	}
	// Имитируем падение гостя: у сеанса 2 нет EndedAt — при старте агент
	// должен пометить его прерванным.
	finalizeInterruptedSessions(root)
	sessions, _ = listLogSessions(root, "c3", false)
	if len(sessions) != 2 {
		t.Fatalf("после finalize ожидалось 2 сеанса")
	}
	for _, session := range sessions {
		if session.EndedAt == "" || session.ExitCode == nil || session.Running {
			t.Fatalf("сеанс %d должен быть завершён: %+v", session.ID, session)
		}
	}
	if !sessions[0].Interrupted || *sessions[0].ExitCode != -1 {
		t.Fatalf("прерванный сеанс должен иметь -1: %+v", sessions[0])
	}
}

func TestClearContainerLogsAndActiveReset(t *testing.T) {
	root := t.TempDir()
	now := time.Now().UTC().Format(time.RFC3339Nano)
	for _, id := range []int{1, 2} {
		if err := writeSessionStart(root, "c4", id, now); err != nil {
			t.Fatal(err)
		}
		if err := finishLogSessionAt(root, "c4", id, now, 0); err != nil {
			t.Fatal(err)
		}
	}
	sdir := sessionsDir(root, "c4")
	if err := os.WriteFile(sessionBaseLogPath(sdir, 1), []byte("old1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(sessionBaseLogPath(sdir, 2), []byte("old2\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	// Чистим только сеанс 1.
	one := 1
	if freed, err := clearContainerLogsOnDisk(root, "c4", &one, nil); err != nil || freed < 5 {
		t.Fatalf("очистка сеанса 1: freed=%d err=%v", freed, err)
	}
	if _, err := os.Stat(sessionJSONPath(sdir, 1)); !os.IsNotExist(err) {
		t.Fatalf("метаданные сеанса 1 должны быть удалены")
	}
	if _, err := os.Stat(sessionBaseLogPath(sdir, 2)); err != nil {
		t.Fatalf("сеанс 2 не должен пострадать: %v", err)
	}
	missing := 99
	if _, err := clearContainerLogsOnDisk(root, "c4", &missing, nil); err != errLogSessionNotFound {
		t.Fatalf("ожидалась ошибка «сеанс не найден», получено %v", err)
	}

	// Активный писатель: очистка всех журналов обнуляет его файл, но
	// оставляет сеанс в списке.
	writer, err := newSessionLogWriter(root, "c5", LogSettings{})
	if err != nil {
		t.Fatalf("newSessionLogWriter: %v", err)
	}
	if _, err := writer.Write([]byte("running log\n")); err != nil {
		t.Fatal(err)
	}
	if err := writeSessionStart(root, "c5", writer.sessionID, now); err != nil {
		t.Fatal(err)
	}
	if _, err := clearContainerLogsOnDisk(root, "c5", nil, writer); err != nil {
		t.Fatalf("очистка всех журналов: %v", err)
	}
	sessions, _ := listLogSessions(root, "c5", true)
	if len(sessions) != 1 || sessions[0].ID != writer.sessionID || sessions[0].LogBytes != 0 {
		t.Fatalf("активный сеанс должен остаться пустым: %+v", sessions)
	}
	if _, err := writer.Write([]byte("after clear\n")); err != nil {
		t.Fatalf("писатель после очистки: %v", err)
	}
	writer.Close()
	sessions, _ = listLogSessions(root, "c5", false)
	if len(sessions) != 1 || sessions[0].LogBytes == 0 {
		t.Fatalf("после очистки новые строки должны писаться: %+v", sessions)
	}
}

func TestPruneLogsByAgeAndSize(t *testing.T) {
	root := t.TempDir()
	now := time.Now().UTC()
	makeSession := func(container string, id int, ended time.Time, logSize int) {
		t.Helper()
		start := ended.Add(-time.Minute).Format(time.RFC3339Nano)
		if err := writeSessionStart(root, container, id, start); err != nil {
			t.Fatal(err)
		}
		if err := finishLogSessionAt(root, container, id, ended.Format(time.RFC3339Nano), 0); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(sessionsDir(root, container), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(sessionBaseLogPath(sessionsDir(root, container), id), make([]byte, logSize), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	makeSession("old", 1, now.Add(-10*24*time.Hour), 100) // старше 7 дней
	makeSession("fresh", 1, now.Add(-2*time.Hour), 1000)
	makeSession("fresh", 2, now.Add(-time.Hour), 1000)
	makeSession("fresh", 3, now.Add(-30*time.Minute), 1000)
	// Активный сеанс свежий, не завершён — его удалять нельзя.
	if err := writeSessionStart(root, "fresh", 4, now.Add(-time.Minute).Format(time.RFC3339Nano)); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(sessionBaseLogPath(sessionsDir(root, "fresh"), 4), make([]byte, 500), 0o644); err != nil {
		t.Fatal(err)
	}

	settings := LogSettings{RetentionDays: 7, MaxTotalBytes: 3000}
	report, err := pruneLogs(root, settings, now)
	if err != nil {
		t.Fatalf("pruneLogs: %v", err)
	}
	if _, err := os.Stat(sessionBaseLogPath(sessionsDir(root, "old"), 1)); !os.IsNotExist(err) {
		t.Fatalf("старый сеанс по возрасту должен быть удалён")
	}
	// Осталось 4 свежих сеанса (3000 байт) + активный 500 = 3500 > 3000,
	// удаляем самый старый завершённый (fresh/1, 1000 байт).
	if _, err := os.Stat(sessionBaseLogPath(sessionsDir(root, "fresh"), 1)); !os.IsNotExist(err) {
		t.Fatalf("самый старый свежий сеанс должен быть удалён по размеру")
	}
	if _, err := os.Stat(sessionBaseLogPath(sessionsDir(root, "fresh"), 4)); err != nil {
		t.Fatalf("активный сеанс удалять нельзя: %v", err)
	}
	if report.DeletedSessions < 2 || report.FreedBytes < 1100 {
		t.Fatalf("неожиданный отчёт очистки: %+v", report)
	}
	if report.TotalBytes > settings.MaxTotalBytes+500 {
		t.Fatalf("итоговый размер слишком большой: %+v", report)
	}

	// Лимит «без ограничений» ничего не удаляет по размеру.
	unlimited := LogSettings{RetentionDays: 0, MaxTotalBytes: 0}
	report, err = pruneLogs(root, unlimited, now)
	if err != nil {
		t.Fatalf("pruneLogs unlimited: %v", err)
	}
	if report.DeletedSessions != 0 {
		t.Fatalf("без ограничений ничего не должно удаляться: %+v", report)
	}
}

func TestLogSettingsFile(t *testing.T) {
	root := t.TempDir()
	if got := loadLogSettingsFile(root); got != defaultLogSettings() {
		t.Fatalf("по умолчанию ожидались настройки из конфига: %+v", got)
	}
	want := LogSettings{RetentionDays: 30, MaxTotalBytes: 500 << 20}
	if err := saveLogSettingsFile(root, want); err != nil {
		t.Fatalf("saveLogSettingsFile: %v", err)
	}
	if got := loadLogSettingsFile(root); got != want {
		t.Fatalf("настройки не прочитались: %+v", got)
	}
	if err := validateLogSettings(LogSettings{RetentionDays: -1}); err == nil {
		t.Fatalf("отрицательный срок должен отклоняться")
	}
	// Битый файл не должен ронять агент — берутся значения по умолчанию.
	if err := os.WriteFile(logSettingsPath(root), []byte("{bad"), 0o644); err != nil {
		t.Fatal(err)
	}
	if got := loadLogSettingsFile(root); got != defaultLogSettings() {
		t.Fatalf("битый файл настроек должен давать умолчания: %+v", got)
	}
	if !strings.Contains(string(mustJSON(defaultLogSettings())), "retentionDays") {
		t.Fatalf("json настроек не содержит retentionDays")
	}
}

func TestWriteLogsRangeAcrossSegments(t *testing.T) {
	root := t.TempDir()
	sdir := sessionsDir(root, "c6")
	if err := os.MkdirAll(sdir, 0o755); err != nil {
		t.Fatal(err)
	}
	// Сегменты в хронологическом порядке: .2 старый, .1, текущий.
	files := []string{
		filepath.Join(sdir, "1.log.2"),
		filepath.Join(sdir, "1.log.1"),
		filepath.Join(sdir, "1.log"),
	}
	for i, content := range []string{"old\n", "mid\n", "new\n"} {
		if err := os.WriteFile(files[i], []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	got := sessionLogFiles(sdir, 1)
	if len(got) != 3 || got[0] != files[0] || got[2] != files[2] {
		t.Fatalf("неверный порядок сегментов: %v", got)
	}
	var b strings.Builder
	if _, err := writeLogsRange(&b, got, 0, -1); err != nil {
		t.Fatalf("writeLogsRange: %v", err)
	}
	if b.String() != "old\nmid\nnew\n" {
		t.Fatalf("неверная склейка: %q", b.String())
	}
	b.Reset()
	if _, err := writeLogsRange(&b, got, 5, -1); err != nil {
		t.Fatalf("writeLogsRange offset: %v", err)
	}
	if b.String() != "id\nnew\n" {
		t.Fatalf("неверный offset: %q", b.String())
	}
}
