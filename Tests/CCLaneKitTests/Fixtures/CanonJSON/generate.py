#!/usr/bin/env python3
"""CanonJSON 골든 벡터 생성기.

오라클(동결 Python cc-swap)의 두 JSON writer와 바이트 동일한 호출로 골든을 만든다:
  - compact 키체인 블롭 writer  → json.dumps(obj, ensure_ascii=False, separators=(",", ":"))
  - pretty  .claude.json writer → json.dumps(obj, ensure_ascii=False, indent=2)

이 벡터들은 Python 자신이 만든 기대 출력이므로, Swift 엔진의 encode(parse(b))==b(정규
코퍼스)와 mint→encode(문자열·정수 골든)가 Python 패리티임을 대칭으로 증명한다.

재현성을 위해 난수 시드를 고정한다. `python3 generate.py`로 재생성한다.
"""
import json
import os
import random
import shutil

BASE = os.path.dirname(os.path.abspath(__file__))
SEED = 0x00C0FFEE


def compact(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"))


def pretty(obj):
    return json.dumps(obj, ensure_ascii=False, indent=2)


def write_bytes(path, data: bytes):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)


def write_text(path, text: str):
    write_bytes(path, text.encode("utf-8"))


# ---------------------------------------------------------------------------
# 정규 코퍼스 — encode(parse(b))==b (양 모드). Python 출력이므로 곧 Python 패리티.
# ---------------------------------------------------------------------------

HANDPICKED = {
    "scalars": {"i": 42, "neg": -7, "f": 0.1, "big": 1e16, "small": 1e-07,
                "t": True, "fa": False, "n": None, "s": "hello"},
    "present_null": {"x": None, "y": "v", "z": 0},
    "nested": {"a": {"b": {"c": [1, 2, {"d": None}]}}, "e": []},
    "empties": {"obj": {}, "arr": [], "nestedEmpty": {"k": {}}},
    "unicode": {"accent": "café", "emoji": "🚀", "cjk": "가나다", "mixed": "a/b café"},
    "slashes": {"path": "a/b/c", "url": "https://x.y/z"},
    "arrays": [1, "two", 3.0, None, True, [], {}, {"k": "v"}],
    "numbers": {"zero": 0, "negzero": -0.0, "exp": 1e-05, "float": 3.14159,
                "bigint": 100000000000000000000},
    "keys_order": {"first": 1, "grove": 2, "last": 3},
    "deep_array": [[[[1]]]],
    "strings_special": {"quote": 'he said "hi"', "backslash": "a\\b", "tab": "x\ty",
                        "newline": "l1\nl2"},
}


def gen_random_value(rng, depth):
    if depth >= 4:
        kind = rng.choice(["int", "float", "str", "bool", "null"])
    else:
        kind = rng.choice(["int", "float", "str", "bool", "null", "arr", "obj"])
    if kind == "int":
        return rng.randint(-1_000_000, 1_000_000)
    if kind == "float":
        return rng.choice([rng.random(), rng.uniform(-1e6, 1e6), 1e-07, 1e16, -0.0])
    if kind == "str":
        alphabet = list('abcXYZ 0/\\"\t\n가café🚀') + [chr(0), chr(1), chr(0x1f), chr(0x7f)]
        return "".join(rng.choice(alphabet) for _ in range(rng.randint(0, 8)))
    if kind == "bool":
        return rng.choice([True, False])
    if kind == "null":
        return None
    if kind == "arr":
        return [gen_random_value(rng, depth + 1) for _ in range(rng.randint(0, 4))]
    obj = {}
    for _ in range(rng.randint(0, 4)):
        obj["k" + str(rng.randint(0, 9999))] = gen_random_value(rng, depth + 1)
    return obj


def write_corpus():
    shutil.rmtree(os.path.join(BASE, "corpus"), ignore_errors=True)
    for name, obj in HANDPICKED.items():
        write_text(os.path.join(BASE, "corpus", "pretty", name + ".json"), pretty(obj))
        write_text(os.path.join(BASE, "corpus", "compact", name + ".json"), compact(obj))
    rng = random.Random(SEED)
    for i in range(40):
        top = gen_random_value(rng, 0)
        # 최상위는 컨테이너로 강제(리프 단독도 유효하나 코퍼스는 문서형).
        if not isinstance(top, (dict, list)):
            top = {"root": top}
        write_text(os.path.join(BASE, "corpus", "pretty", f"rand_{i:03d}.json"), pretty(top))
        write_text(os.path.join(BASE, "corpus", "compact", f"rand_{i:03d}.json"), compact(top))


# ---------------------------------------------------------------------------
# 문자열 이스케이퍼 골든 — content → .mint(String) → encode(.compact) == json.dumps.
# 유일하게 우리 이스케이퍼가 실제로 도는 경로. C0 전수 + 특수문자.
# ---------------------------------------------------------------------------

def write_strings():
    d = os.path.join(BASE, "strings")
    shutil.rmtree(d, ignore_errors=True)
    cases = {}
    for cp in range(0x00, 0x20):  # C0 전수 — 단축형 vs \u00xx 분기 검증
        cases[f"c0_{cp:02x}"] = chr(cp)
    cases.update({
        "quote": 'a"b',
        "backslash": "a\\b",
        "slash": "a/b",
        "del": "a\x7fb",
        "u2028": "a b",
        "u2029": "a b",
        "accent": "café",
        "emoji": "🚀ok",
        "cjk": "가나다",
        "empty": "",
        "space": "a b c",
        "mixed": 'tab\there "q" \\ / é 🚀 \x00 \x1f',
    })
    rng = random.Random(SEED ^ 0x5555)
    alphabet = list('abcXYZ 0/\\"\t\n\r가café🚀') + [chr(0), chr(1), chr(0x0b), chr(0x1f), chr(0x7f)]
    for i in range(20):
        cases[f"rand_{i:02d}"] = "".join(rng.choice(alphabet) for _ in range(rng.randint(0, 10)))
    for name, content in cases.items():
        write_bytes(os.path.join(d, name + ".in"), content.encode("utf-8"))
        write_bytes(os.path.join(d, name + ".out"),
                    json.dumps(content, ensure_ascii=False).encode("utf-8"))


# ---------------------------------------------------------------------------
# 민트-키 골든 — 공개 JSONObject.set(name, …)이 민트하는 키가 방출될 때의 바이트.
# 값 문자열과 달리 키는 emitKey 경로를 타므로 별도 오라클 핀이 필요하다(공개 변형 API로
# 새 키를 넣는 것은 하류 Vault 변형의 헤드라인 연산이다).
# ---------------------------------------------------------------------------

def write_mint_keys():
    d = os.path.join(BASE, "mint-keys")
    shutil.rmtree(d, ignore_errors=True)
    cases = {
        "plain": "abc",
        "quote": 'a"b',
        "backslash": "a\\b",
        "slash": "a/b",
        "control": "a\tb\nc\x01d",
        "unicode": "café🚀가",
        "space": "a b c",
    }
    for name, key in cases.items():
        write_bytes(os.path.join(d, name + ".in"), key.encode("utf-8"))
        obj = {key: 1}
        write_text(os.path.join(d, name + ".compact"), compact(obj))
        write_text(os.path.join(d, name + ".pretty"), pretty(obj))


# ---------------------------------------------------------------------------
# Int64 골든 — .mint(Int64) → encode == str(int). 경계 + 생성 범위 + 무작위.
# ---------------------------------------------------------------------------

def write_ints():
    values = [0, 1, -1, 42, 1000, -1000, 2, 3, 9999,
              9223372036854775807, -9223372036854775808,  # Int64 경계
              1234567890, -987654321]
    rng = random.Random(SEED ^ 0xAAAA)
    for _ in range(20):
        values.append(rng.randint(-9223372036854775808, 9223372036854775807))
    lines = [f"{v}\t{json.dumps(v)}" for v in values]  # json.dumps(int) == str(int)
    write_text(os.path.join(BASE, "ints.tsv"), "\n".join(lines) + "\n")


# ---------------------------------------------------------------------------
# raw 숫자 골든 — 파스→방출 verbatim. float·지수·초-Int64·subnormal·-0.0.
# Python이 파스 가능한(json.loads) 유효 RFC 토큰임을 검증하며 verbatim 보존을 확인한다.
# 대문자 E·명시적 +지수는 Python이 방출하진 않지만 CC가 낼 수 있는 형태 — 우리는 바이트 보존.
# ---------------------------------------------------------------------------

def write_numbers_raw():
    tokens = [
        "0", "-0", "1", "-1", "42", "3.14", "-0.0", "0.1", "0.000001",
        "1e-07", "1e+16", "1E-05", "1E+16", "1.5e10", "1.5E10",
        "5e-324", "2.2250738585072014e-308",
        "100000000000000000000",                 # 10^20, Int64 초과
        "123456789012345678901234567890",        # 임의 정밀도 정수
        "-9223372036854775809",                  # Int64.min - 1
        "9223372036854775808",                   # Int64.max + 1
    ]
    for t in tokens:
        assert isinstance(json.loads(t), (int, float)), f"invalid number token: {t}"
    write_text(os.path.join(BASE, "numbers-raw.tsv"), "\n".join(tokens) + "\n")


if __name__ == "__main__":
    write_corpus()
    write_strings()
    write_mint_keys()
    write_ints()
    write_numbers_raw()
    print("CanonJSON fixtures generated under", BASE)
