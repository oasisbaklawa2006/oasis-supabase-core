#!/usr/bin/env python3
"""Validate the reviewed, ordered WA deployment evidence chain without production access.

Append a reviewed pin after each authorized migration release. Never auto-select an
artifact or a run supplied at dispatch. Historical entries remain immutable.
"""
import json
import re
import sys
from zipfile import BadZipFile, ZipFile

# Single source of truth shared by issuance, verification and archive validation.
PINS = (
    {
        "sha": "4a204461f35db89db6c01582ca356d834d08b55f",
        "run": 49574732406,
        "attempt": 2,
        "job": 152682653080,
        "artifact": 16900468776,
        "digest": "1e101ef95667fba1e1f6af58133eca5ea37382cb22cf5f987f92dc23866adc0a",
        "before_count": 544,
        "before_version": "20261214074500",
        "canonical_count": 560,
        "remote_count": 546,
        "latest_version": "20261215120000",
        "versions": ["20261215103000", "20261215120000"],
    },
    {
        "sha": "d0a68796009538aec157118053789304eb19e1a2",
        "run": 49617277357,
        "attempt": 1,
        "job": 152807121799,
        "artifact": 16916972978,
        "digest": "1d45d17b35fa53525f7cf7b8de93c9baf3ee4957394ffcc4ee79375879643a36",
        "before_count": 546,
        "before_version": "20261215120000",
        "canonical_count": 561,
        "remote_count": 547,
        "latest_version": "20261215140000",
        "versions": ["20261215140000"],
    },
    {
        "sha": "aa5cd9eb916d3ee7224c244973f454f2c7c3d4e8",
        "run": 49849596676,
        "attempt": 1,
        "job": 153610182139,
        "artifact": 17025041678,
        "digest": "1338a50c338528c734bb2a37c5c160cdcf3145c18fac9f48dfec3bf7dc4302a1",
        "before_count": 547,
        "before_version": "20261215140000",
        "canonical_count": 562,
        "remote_count": 548,
        "latest_version": "20261216150000",
        "versions": ["20261216150000"],
    },
    {
        "sha": "6b1682505eb29a21a37f24078d8a3270335deaa1",
        "run": 49918126984,
        "attempt": 1,
        "job": 153855944286,
        "artifact": 17055439318,
        "digest": "eb6c83394006c9bb092cf179f1307f7bb86c146070a2b38b715cd012fb2a4457",
        "before_count": 548,
        "before_version": "20261216150000",
        "canonical_count": 564,
        "remote_count": 550,
        "latest_version": "20261216210000",
        "versions": ["20261216190000", "20261216210000"],
    },
    {
        "sha": "523701198de0f0e86586506f57bffcf99e093013",
        "run": 50466924366,
        "attempt": 1,
        "job": 155721247705,
        "artifact": 17303306762,
        "digest": "724ef28245f18411d366f3087fc73e436fc61423a8b598966d65931cc3ce3953",
        "before_count": 550,
        "before_version": "20261216210000",
        "canonical_count": 573,
        "remote_count": 559,
        "latest_version": "20261218050758",
        "versions": ["20261217120000", "20261217130000", "20261217140000", "20261217150000", "20261217160000", "20261217170000", "20261217224500", "20261218043620", "20261218050758"],
    },
    {
        "sha": "f40ec0fed9639974aad41310c2d7bb440124c774",
        "run": 50725176699,
        "attempt": 2,
        "job": 156530982821,
        "artifact": 17406652430,
        "digest": "0565b34a65b1e6002fba28f16d7330ea66caae69046c504350f14e8e2893a141",
        "before_count": 559,
        "before_version": "20261218050758",
        "canonical_count": 576,
        "remote_count": 562,
        "latest_version": "20261220130000",
        "versions": ["20261219193000", "20261220120000", "20261220130000"],
    },
    {
        "sha": "9aff563a0096b7f05ab393becfc8330a63f36990",
        "run": 50824492899,
        "attempt": 1,
        "job": 156859840128,
        "artifact": 17449756255,
        "digest": "c310f2e86df39e69b1f95095cde48e03e78f59f8f42551009c12dccd0350ff5a",
        "before_count": 562,
        "before_version": "20261220130000",
        "canonical_count": 578,
        "remote_count": 564,
        "latest_version": "20261221090000",
        "versions": ["20261221080000", "20261221090000"],
    },
    {
        "sha": "632e571a069cfe3ebe1a4fb254cca676ffc578c1",
        "run": 50868750982,
        "attempt": 1,
        "job": 157014454324,
        "artifact": 17468780889,
        "digest": "d57b4435b56c7325f5ba0751262dbcaedfd6a4bb5b39aad73021858e256f45e2",
        "before_count": 564,
        "before_version": "20261221090000",
        "canonical_count": 579,
        "remote_count": 565,
        "latest_version": "20261221200000",
        "versions": ["20261221200000"],
    },
    {
        "sha": "ec80358934c8be41c7e9843adafbf3afe1389f48",
        "run": 51333159868,
        "attempt": 1,
        "job": 158590703954,
        "artifact": 17663128993,
        "digest": "10a8452d412f320fa7bb31307637bb03da477ab4219b1af158941149504dc9b0",
        "before_count": 565,
        "before_version": "20261221200000",
        "canonical_count": 583,
        "remote_count": 569,
        "latest_version": "20261223110000",
        "versions": ["20261222120000", "20261222150000", "20261223100000", "20261223110000"],
    },
    {
        "sha": "9d358413e5e9b70dbd0185635c446c3ae61e8d94",
        "run": 51415538624,
        "attempt": 1,
        "job": 158879938188,
        "artifact": 17697384345,
        "digest": "52d5bf5c8b3ab520cda9a80b4f4d6ba981f4dd74a8c34fdbc3f46377ff718c83",
        "before_count": 569,
        "before_version": "20261223110000",
        "canonical_count": 584,
        "remote_count": 570,
        "latest_version": "20261223120000",
        "versions": ["20261223120000"],
    },
    {
        "sha": "975ca71903d12868c2535376c06e0d4b498134cd",
        "run": 51440720579,
        "attempt": 1,
        "job": 158962663397,
        "artifact": 17710006764,
        "digest": "39693bb649f665a75a261082067faa47c0c0a85a09b017a47b8f097a0ac98ef6",
        "before_count": 570,
        "before_version": "20261223120000",
        "canonical_count": 588,
        "remote_count": 574,
        "latest_version": "20261223133000",
        "versions": ["20261223130000", "20261223131000", "20261223132000", "20261223133000"],
    },
    {
        "sha": "bdf54cc9cd7ad38e6eab7ead348763b4eccd9216",
        "run": 51458632396,
        "attempt": 1,
        "job": 159021965286,
        "artifact": 17716127524,
        "digest": "550cbe3c2f2e0d9c8538d399299c4cdc0b99406052223fe8b140cd56385cc790",
        "before_count": 574,
        "before_version": "20261223133000",
        "canonical_count": 598,
        "remote_count": 584,
        "latest_version": "20261223172000",
        "versions": ["20261223140000", "20261223140100", "20261223140200", "20261223140300", "20261223150000", "20261223160000", "20261223161000", "20261223170000", "20261223171000", "20261223172000"],
    },
)


def require(ok, message):
    if not ok:
        raise ValueError(message)


def validate_pins(pins):
    require(bool(pins), "empty deployment chain")
    for index, pin in enumerate(pins):
        require(re.fullmatch(r"[0-9a-f]{40}", pin["sha"])
                and re.fullmatch(r"[0-9a-f]{64}", pin["digest"]),
                "invalid deployment hash")
        require(all(type(pin[k]) is int and pin[k] > 0
                    for k in ("run", "attempt", "job", "artifact", "before_count",
                              "canonical_count", "remote_count")),
                "invalid deployment metadata")
        versions = pin["versions"]
        require(bool(versions) and sorted(set(versions)) == versions
                and all(re.fullmatch(r"[0-9]{14}", v) for v in versions)
                and re.fullmatch(r"[0-9]{14}", pin["before_version"])
                and pin["before_version"] < versions[0]
                and pin["latest_version"] == versions[-1]
                and pin["remote_count"] == pin["before_count"] + len(versions),
                "invalid pinned migration delta")
        if index:
            previous = pins[index - 1]
            require(pin["before_count"] == previous["remote_count"]
                    and pin["before_version"] == previous["latest_version"]
                    and pin["canonical_count"] == previous["canonical_count"] + len(versions),
                    "noncontiguous deployment pins")
    for key in ("sha", "run", "job", "artifact", "digest"):
        require(len({pin[key] for pin in pins}) == len(pins),
                "duplicate deployment pin: " + key)


def remote_versions(text):
    versions = []
    for line in text.splitlines():
        cols = line.split("|")
        if len(cols) >= 2 and re.fullmatch(r"[0-9]{14}", cols[1].strip().strip(chr(96))):
            versions.append(cols[1].strip().strip(chr(96)))
    require(len(set(versions)) == len(versions), "duplicate remote version")
    return set(versions)


def validate(read, pin):
    before = remote_versions(read("production-migration-list-before.txt"))
    after = remote_versions(read("production-migration-list-after.txt"))
    versions = set(pin["versions"])
    require(len(before) == pin["before_count"] and len(after) == pin["remote_count"]
            and before < after and after - before == versions
            and max(before) == pin["before_version"]
            and max(after) == pin["latest_version"], "incorrect migration delta")
    applied = re.findall(r"Applying migration ([0-9]{14})_[^\n]+\.sql",
                         read("production-db-push-result.txt"))
    require(len(applied) == len(versions) and set(applied) == versions, "incorrect CLI apply delta")
    p = json.loads(read("production-migration-provenance.json"))
    require(p["status"] == "success" and p["workflow_run_id"] == str(pin["run"])
            and p["workflow_run_attempt"] == str(pin["attempt"]) and p["core_commit_sha"] == pin["sha"]
            and p["production_project_ref"] == "tcxvcatsqqertcnycuop"
            and p["previous_production_max_version"] == max(before)
            and p["new_production_max_version"] == max(after), "wrong deployment provenance")
    rows = json.loads(read("production-migration-applied-versions.json"))
    require(rows == p["applied_versions"] and len(rows) == len(versions)
            and {r["version"] for r in rows} == versions, "wrong applied-version records")
    report = read("production-migration-ledger-report.txt").splitlines()
    require({"Status: SUCCESS", f"Local migration count: {pin['canonical_count']}",
             f"Remote migration count: {pin['remote_count']}",
             f"Latest remote version: {pin['latest_version']}"} <= set(report)
            and report[-2:] == ["Pending append-only versions:", "none"], "ledger not reconciled")
    require(read("production-schema-semantic-diff.txt").strip() == "none"
            and bool(read("production-contract-smoke.txt").strip()), "missing successful contract evidence")
    return before, after


def verify_continuity(previous, before):
    if previous is not None:
        require(previous == before, "deployment ledger continuity mismatch")


def read_archive(path, pin):
    with ZipFile(path) as archive:
        def read(name):
            matches = [i for i in archive.infolist() if i.filename == name]
            require(len(matches) == 1 and matches[0].file_size <= 10_000_000,
                    "missing, duplicate or oversized evidence: " + name)
            return archive.read(matches[0]).decode("utf-8")
        return validate(read, pin)


def main(args):
    validate_pins(PINS)
    if args == ["--pins"]:
        print(json.dumps(PINS))
        return
    require(len(args) == len(PINS), "exact reviewed deployment archives required in order")
    previous = None
    for path, pin in zip(args, PINS):
        before, after = read_archive(path, pin)
        verify_continuity(previous, before)
        previous = after
    print("\n".join(sorted(previous)))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (ValueError, KeyError, TypeError, OSError, BadZipFile) as exc:
        sys.exit(f"WA_DB_EVIDENCE_REJECTED: {exc}")
