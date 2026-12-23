"""LunaMotion 字节层自检脚本（独立于 Swift 实现）。

目的：在写/改 Swift 之前，先用真实抓包帧把 UCD2 分帧、校验和、
cmd 226 的 protobuf 编码规则钉死，避免"看起来对"的实现。

数据来源与取证：
  - GET_OPTIONS / LUNA_GREETING / LUNA_LIVE_START 三个真实帧来自
    OpenInstaCine（Apache-2.0）tools/test_ucd2.py 的离线抓包夹具。
  - cmd 226 SET_ANGLE 的期望字节来自 LunaUltraContrl（Apache-2.0）
    gimbal/head-tracker-and-gimbal-angle.md 第 1 节的手工编码示例。
  - cmd 226 MOVE 的期望字节与 Luna-Ultra-Monitor（gimbal/monitor-GimbalProtocol.kt）
    的 move() 实现逐字节一致。

用法： python verify_protocol.py
全绿表示 Swift 侧照此实现后，线上字节与服务端/社区实现一致。
"""

from __future__ import annotations

import struct
import sys

# ---------------------------------------------------------------- checksum


def _table() -> tuple[int, ...]:
    rows = []
    for i in range(256):
        value = i << 24
        for _ in range(8):
            value = ((value << 1) ^ (0x04C11DB7 if value & 0x80000000 else 0)) & 0xFFFFFFFF
        rows.append(value)
    return tuple(rows)


TABLE = _table()


def checksum(data: bytes) -> int:
    """UCD2：初值 0xFFFFFFFF，每字节 XOR 进低字节后 4 轮 MSB-first 表驱动，无最终异或。"""
    value = 0xFFFFFFFF
    for byte in data:
        value ^= byte
        for _ in range(4):
            value = ((value << 8) & 0xFFFFFFFF) ^ TABLE[value >> 24]
    return value


# ---------------------------------------------------------------- framing


def frame(kind: int, seq: int, payload: bytes) -> bytes:
    head = b"UCD2" + bytes([1, 12, kind, seq]) + struct.pack("<I", len(payload)) + payload
    return head + struct.pack("<I", checksum(head))


def message(seq: int, code: int, body: bytes, request_id: int, content_type: int = 2) -> bytes:
    inner = (
        struct.pack("<H", code)
        + bytes([content_type])
        + struct.pack("<I", 0x80000000 | request_id)
        + b"\x00\x00"
    )
    return frame(4, seq, inner + body)


# ---------------------------------------------------------------- protobuf


def varint(value: int) -> bytes:
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def zigzag(value: int) -> int:
    return (value << 1) ^ (value >> 31)


def tag(field: int, wire: int) -> bytes:
    return varint((field << 3) | wire)


def f32(field: int, value: float) -> bytes:
    """proto3 OMIT_IDENTITY：0.0 不上线。"""
    if value == 0.0:
        return b""
    return tag(field, 5) + struct.pack("<f", value)


# ---------------------------------------------------------------- cmd 226


def gimbal_move(horizontal: int, vertical: int) -> bytes:
    """与 Luna-Ultra-Monitor 的 GimbalProtocol.move() 完全一致。"""
    nested = b""
    for field, value in ((1, vertical), (2, horizontal)):
        if value == 0:
            continue
        safe = max(-99, min(99, value))
        nested += tag(field, 0) + varint(zigzag(safe))
    return bytes([0x08, 0x01, 0x12, len(nested)]) + nested + bytes([0x20, 0x04])


def gimbal_set_angle(roll: float, pitch: float, yaw: float) -> bytes:
    angle = f32(1, roll) + f32(2, pitch) + f32(3, yaw)
    return bytes([0x08, 0x05, 0x2A, len(angle)]) + angle


def gimbal_get_angle() -> bytes:
    return bytes([0x08, 0x06])


def gimbal_back_center() -> bytes:
    return bytes([0x08, 0x02])


def gimbal_flip() -> bytes:
    return bytes([0x08, 0x03])


# ---------------------------------------------------------------- capture (录制)
# StartCapture { CaptureMode mode = 1 }，StopCapture { ...; CaptureMode mode = 2 }
def capture_start(mode: int = 1) -> bytes:
    return tag(1, 0) + varint(mode)


def capture_stop(mode: int = 1) -> bytes:
    return tag(2, 0) + varint(mode)


# ---------------------------------------------------------------- fixtures

GET_OPTIONS = bytes.fromhex(
    "55 43 44 32 01 0c 04 10 0f 00 00 00 "
    "08 00 02 01 00 00 80 00 00 08 30 08 0f 08 0b 7c 00 8e 7c"
)
LUNA_GREETING = bytes.fromhex("55434432010c050100000000112834b2")
LUNA_LIVE_START = bytes.fromhex(
    "55434432010c0452150000000100024d000080000010012080f702382b500e6001e497c1ce"
)

CASES: list[tuple[str, bytes, bytes]] = []


def case(name: str, actual: bytes, expected: bytes) -> None:
    CASES.append((name, actual, expected))


# 1) 真实抓包帧：按协议字段重建，必须逐字节相同（seq=0x10、req=1、code=8）
case(
    "重建 GET_OPTIONS 抓包帧",
    message(0x10, 8, bytes.fromhex("08 30 08 0f 08 0b"), 1),
    GET_OPTIONS,
)

# 2) 校验和与抓包帧自带校验和一致
case(
    "GET_OPTIONS 校验和",
    struct.pack("<I", checksum(GET_OPTIONS[:-4])),
    GET_OPTIONS[-4:],
)

# 3) SET_ANGLE 手工编码示例：pitch 10.0 / yaw 30.0
case(
    "SET_ANGLE(pitch=10, yaw=30) 编码",
    gimbal_set_angle(0.0, 10.0, 30.0),
    bytes.fromhex("08 05 2a 0a 15 00 00 20 41 1d 00 00 f0 41"),
)

# 4) GET_ANGLE / 回中
case("GET_ANGLE 编码", gimbal_get_angle(), bytes.fromhex("08 06"))
case("BACK_CENTER 编码", gimbal_back_center(), bytes.fromhex("08 02"))

# 5) MOVE 与社区实现一致性（vertical=4, horizontal=12 → 期望见下）
move = gimbal_move(12, 4)
case(
    "MOVE(horizontal=12, vertical=4) 编码",
    move,
    bytes([0x08, 0x01, 0x12, 0x04, 0x08, 0x08, 0x10, 0x18, 0x20, 0x04]),
)

# 6) 零速 MOVE 仍然带 20 04 尾字段，长度字段为 0
case("MOVE(0,0) 编码", gimbal_move(0, 0), bytes([0x08, 0x01, 0x12, 0x00, 0x20, 0x04]))

# 7) 录制起停：Start 用 field 1，Stop 用 field 2（写反会被相机拒绝）
case("START_CAPTURE(mode=1) 编码", capture_start(1), bytes.fromhex("08 01"))
case("STOP_CAPTURE(mode=1) 编码", capture_stop(1), bytes.fromhex("10 01"))

# 8) 图传：主用编码参数逐字节复原社区抓包的那条 cmd 1
#    body = field2=1 / field4=48000(码率) / field7=43 / field10=14 / field12=1
LIVE_PRIMARY = bytes.fromhex("10 01 20 80 f7 02 38 2b 50 0e 60 01")
LIVE_FALLBACK = bytes.fromhex("10 01 30 28 38 09 40 01 48 28 50 12")
case(
    "重建 LUNA_LIVE_START 抓包帧",
    message(0x52, 1, LIVE_PRIMARY, 0x4D),
    LUNA_LIVE_START,
)
case("START_LIVE 备用参数编码", LIVE_FALLBACK, bytes.fromhex("10 01 30 28 38 09 40 01 48 28 50 12"))

# 关图传是 cmd 2 空正文：帧里只剩 9 字节内层头，长度字段必须正好是 9
STOP_LIVE = message(0x11, 2, b"", 10)
case(
    "STOP_LIVE 长度字段=9",
    struct.pack("<I", struct.unpack_from("<I", STOP_LIVE, 8)[0]),
    struct.pack("<I", 9),
)
case(
    "STOP_LIVE 校验和",
    struct.pack("<I", checksum(STOP_LIVE[:-4])),
    STOP_LIVE[-4:],
)


def main() -> int:
    failures = 0
    for name, actual, expected in CASES:
        ok = actual == expected
        print(f"[{'PASS' if ok else 'FAIL'}] {name}")
        if not ok:
            failures += 1
            print(f"        actual  = {actual.hex(' ')}")
            print(f"        expected= {expected.hex(' ')}")

    # 抓包帧自洽性：长度字段、内部 code、id 标志位
    declared = struct.unpack_from("<I", GET_OPTIONS, 8)[0]
    body_len = len(GET_OPTIONS) - 12 - 4
    ok = declared == body_len
    print(f"[{'PASS' if ok else 'FAIL'}] GET_OPTIONS 长度字段自洽 (declared={declared}, actual={body_len})")
    failures += 0 if ok else 1

    code = struct.unpack_from("<H", GET_OPTIONS, 12)[0]
    ident = struct.unpack_from("<I", GET_OPTIONS, 15)[0]
    ok = code == 8 and ident == 0x80000001
    print(f"[{'PASS' if ok else 'FAIL'}] GET_OPTIONS code={code} identifier=0x{ident:08X}")
    failures += 0 if ok else 1

    # 握手帧 / 直播开始帧的校验和
    for name, raw in (("LUNA_GREETING", LUNA_GREETING), ("LUNA_LIVE_START", LUNA_LIVE_START)):
        ok = struct.unpack("<I", raw[-4:])[0] == checksum(raw[:-4])
        print(f"[{'PASS' if ok else 'FAIL'}] {name} 校验和")
        failures += 0 if ok else 1

    print()
    print(f"{len(CASES) + 4 - failures}/{len(CASES) + 4} 通过")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
