"""Simulate a monitor over a local pseudo-terminal. No devices are opened."""
import concurrent.futures, os, pathlib, pty, select, subprocess, tempfile, time

def check(mode):
    master, slave = pty.openpty()
    child = subprocess.Popen([exe, os.ttyname(slave), mode], stdout=subprocess.PIPE)
    try:
        os.set_blocking(master, False)
        tx = b""
        received = []
        deadline = time.monotonic() + 6
        while child.poll() is None and time.monotonic() < deadline:
            if not select.select([master], [], [], .05)[0]:
                continue
            tx += os.read(master, 1024)
            if len(tx) < 24:
                continue
            packet, tx = tx[:24], tx[24:]
            cmd = packet[4:8]
            assert packet == b"5FF5" + cmd + b"000000000000A0FA"
            received.append(cmd)
            if mode == "drop":
                os.close(master)
                master = -1
                break
            if mode == "silent":
                continue
            if mode == "corrupt":
                os.write(master, b"5FF5F00A103100000000DEAD5FF5F00A130X00000000A0FA")
                continue
            if cmd == b"0A10":
                reply = b"5FF5F00A103111100000A0FA"
            elif cmd == b"0A13":
                reply = b"5FF5000A130200000000A0FA"
                if mode == "other":
                    reply = reply.replace(b"1302", b"1305")
            else:
                assert cmd == b"2001"
                reply = b"5FF5F020000000000000A0FA"
            os.write(master, b"junk5FF5BEEF" + reply[:3])
            time.sleep(.01)
            os.write(master, reply[3:].lower() + b"\r\n")
        out, _ = child.communicate(timeout=2)
        assert child.returncode == 0 and out == b"OK\n", (mode, received)
        queries = [b"0A10", b"0A13"]
        expected = {"wake": [b"2001"] + queries + [b"2001"]*2,
                    "normal": queries + [b"2001"]*2, "other": queries,
                    "drop": queries[:1], "silent": queries*2, "corrupt": queries*2}
        assert received == expected[mode], (mode, received)
        return mode
    finally:
        if child.poll() is None:
            child.kill()
            child.wait()
        if master >= 0:
            os.close(master)
        os.close(slave)

if __name__ == "__main__":
    os.chdir(pathlib.Path(__file__).parent)
    with tempfile.TemporaryDirectory() as tmp:
        exe = os.path.join(tmp, "test")
        subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", "test.c", "link.c", "-o", exe], check=True)
        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            print("Passed:", ", ".join(pool.map(check, ("normal", "silent", "other", "drop", "wake", "corrupt"))))
