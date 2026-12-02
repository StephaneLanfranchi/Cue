"""Run the shared mailbox and its relay for the lifetime of the macOS application."""
import fcntl
import os
from pathlib import Path
import signal
import select
import sys
import threading

sys.path.insert(0, str(Path(__file__).resolve().parent))
import mailbox_relay as relay
from localization import tr
from planning import parallel_steps


def stop(*_):
    raise SystemExit


def watch_application():
    # The app holds the only writer. A normal quit and a crash both close it.
    while os.read(0, 1):
        pass
    os.kill(os.getpid(), signal.SIGTERM)


def main():
    os.umask(0o077)
    signal.signal(signal.SIGTERM, stop)
    threading.Thread(target=watch_application, daemon=True).start()
    relay.ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (relay.ROOT / "app-session.lock").open("a") as lock:
        # Multiple windows or app instances must never process a request twice.
        fcntl.flock(lock, fcntl.LOCK_EX)
        # Initialize before starting any thread that reads or writes local state.
        relay.open_mailbox().close()
        fifo = relay.ROOT / "relay.wake"
        try:
            os.mkfifo(fifo, 0o600)
        except FileExistsError:
            pass
        fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
        stop_workers = parallel_steps.start_workers(relay.ROOT)
        chats = relay.ChatWorkers()
        try:
            while True:
                try:
                    relay.main(chats)
                except Exception as error:
                    print(tr("Relay polling interrupted ({0})").format(type(error).__name__), file=sys.stderr, flush=True)
                # The timeout also covers retry deadlines and completed background turns.
                ready, _, _ = select.select([fd], [], [], 5)
                if ready:
                    os.read(fd, 65536)
        finally:
            os.close(fd)
            chats.close()
            stop_workers()


if __name__ == "__main__":
    main()
