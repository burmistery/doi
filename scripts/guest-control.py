#!/usr/bin/env python3
"""Одна команда по каналу управления гостём (hostfwd QEMU → :2376).

Использование:
    guest-control.py <port> <command> [timeout_seconds]

Печатает ответ гостя в stdout, ничего не добавляя. Код возврата 0, если
соединение и команда завершились (ошибку команды вызывающий разбирает по
тексту ответа `err ...`).
"""
import socket
import sys


def main() -> int:
    if len(sys.argv) < 3:
        print("использование: guest-control.py <port> <command> [timeout]", file=sys.stderr)
        return 2
    port = int(sys.argv[1])
    command = sys.argv[2]
    timeout = float(sys.argv[3]) if len(sys.argv) > 3 else 600.0
    with socket.create_connection(("127.0.0.1", port), timeout=timeout) as sock:
        sock.settimeout(timeout)
        # Не закрываем write-половину сразу: socat EXEC при EOF на сокете может
        # завершить обработчик раньше, чем тот напечатает ответ (особенно для
        # долгих команд snapshots/freeze/thaw). Ждём закрытия соединения
        # обработчиком (он выходит после ответа).
        sock.sendall((command + "\n").encode("utf-8"))
        chunks = []
        while True:
            try:
                data = sock.recv(65536)
            except socket.timeout:
                print(f"таймаут ожидания ответа на команду {command!r} ({timeout} с)", file=sys.stderr)
                return 1
            if not data:
                break
            chunks.append(data)
    sys.stdout.write(b"".join(chunks).decode("utf-8", "replace"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
