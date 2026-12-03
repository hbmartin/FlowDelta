"""Structural checks for flowdelta outputs, used by smoke.py. Each check returns a list of problems (empty = pass).

The SARIF check applies the required properties and value constraints of the OASIS SARIF 2.1.0 schema
(sarif-schema-2.1.0.json, errata 01) that a log of this shape can break, written from the schema, not from
FlowDelta's own test helper:

- sarifLog: `version` == "2.1.0" and `runs` (array) are required;
- run: `tool` required; tool: `driver` required; toolComponent: `name` required;
- reportingDescriptor (rule): `id` required;
- result: `message` required; message: `text` or `id` required; `level` in none/note/warning/error;
  `ruleIndex` >= -1 and, when given, a valid index into the driver's rules whose id equals `ruleId`;
- location: `id` >= -1; physicalLocation: `artifactLocation` or `address` required;
- region: startLine >= 1, startColumn >= 1, endLine >= startLine, endColumn >= 1, end not before start;
- codeFlow: `threadFlows` required, minItems 1; threadFlow: `locations` required, minItems 1;
- run.columnKind in utf16CodeUnits/unicodeCodePoints; partialFingerprints values are strings;
- relatedLocations unique (uniqueItems);
- GitHub code scanning: each result needs at least one location.
"""

from __future__ import annotations

import json

LEVELS = {"none", "note", "warning", "error"}


def _region(region: dict, path: str, problems: list[str]) -> None:
    start_line = region.get("startLine")
    if start_line is None:
        if "charOffset" not in region and "byteOffset" not in region:
            problems.append(f"{path}: startLine or an offset is required")
        return
    start_column = region.get("startColumn", 1)
    end_line = region.get("endLine", start_line)
    end_column = region.get("endColumn")
    for key, value in (("startLine", start_line), ("startColumn", start_column), ("endLine", end_line)):
        if not isinstance(value, int) or value < 1:
            problems.append(f"{path}.{key}: must be an integer >= 1, is {value!r}")
    if end_column is not None and (not isinstance(end_column, int) or end_column < 1):
        problems.append(f"{path}.endColumn: must be an integer >= 1, is {end_column!r}")
    if isinstance(end_line, int) and isinstance(start_line, int) and end_line < start_line:
        problems.append(f"{path}: endLine before startLine")
    if end_line == start_line and isinstance(end_column, int) and isinstance(start_column, int):
        if end_column < start_column:
            problems.append(f"{path}: endColumn before startColumn on one line")


def _location(location: dict, path: str, problems: list[str]) -> None:
    if not isinstance(location, dict):
        problems.append(f"{path}: not an object")
        return
    if "id" in location and (not isinstance(location["id"], int) or location["id"] < -1):
        problems.append(f"{path}.id: must be an integer >= -1")
    physical = location.get("physicalLocation")
    if physical is not None:
        if "artifactLocation" not in physical and "address" not in physical:
            problems.append(f"{path}.physicalLocation: artifactLocation or address is required")
        artifact = physical.get("artifactLocation", {})
        if "uri" in artifact and not isinstance(artifact["uri"], str):
            problems.append(f"{path}.physicalLocation.artifactLocation.uri: not a string")
        if "region" in physical:
            _region(physical["region"], f"{path}.physicalLocation.region", problems)
        if "contextRegion" in physical:
            _region(physical["contextRegion"], f"{path}.physicalLocation.contextRegion", problems)
    if "message" in location:
        _message(location["message"], f"{path}.message", problems)


def _message(message: dict, path: str, problems: list[str]) -> None:
    if not isinstance(message, dict) or ("text" not in message and "id" not in message):
        problems.append(f"{path}: text or id is required")


def sarif(text: str) -> list[str]:
    problems: list[str] = []
    log = json.loads(text)
    if log.get("version") != "2.1.0":
        problems.append("$.version: must be 2.1.0")
    runs = log.get("runs")
    if not isinstance(runs, list):
        return problems + ["$.runs: required array"]
    for run_index, run in enumerate(runs):
        path = f"$.runs[{run_index}]"
        driver = (run.get("tool") or {}).get("driver")
        if not isinstance(driver, dict):
            problems.append(f"{path}.tool.driver: required")
            continue
        if not isinstance(driver.get("name"), str):
            problems.append(f"{path}.tool.driver.name: required")
        rules = driver.get("rules", [])
        rule_ids = [rule.get("id") for rule in rules]
        if any(not isinstance(rule_id, str) for rule_id in rule_ids) or len(set(rule_ids)) != len(rule_ids):
            problems.append(f"{path}.tool.driver.rules: every rule needs a unique string id")
        for rule_index, rule in enumerate(rules):
            level = (rule.get("defaultConfiguration") or {}).get("level")
            if level is not None and level not in LEVELS:
                problems.append(f"{path}.rules[{rule_index}]: bad level {level!r}")
        if "columnKind" in run and run["columnKind"] not in ("utf16CodeUnits", "unicodeCodePoints"):
            problems.append(f"{path}.columnKind: bad value")
        for result_index, result in enumerate(run.get("results", [])):
            result_path = f"{path}.results[{result_index}]"
            _message(result.get("message"), f"{result_path}.message", problems)
            if "level" in result and result["level"] not in LEVELS:
                problems.append(f"{result_path}.level: bad value")
            if "ruleIndex" in result:
                rule_index = result["ruleIndex"]
                if not isinstance(rule_index, int) or rule_index < -1:
                    problems.append(f"{result_path}.ruleIndex: must be >= -1")
                elif rule_index >= 0:
                    if rule_index >= len(rules):
                        problems.append(f"{result_path}.ruleIndex: out of range")
                    elif "ruleId" in result and rules[rule_index].get("id") != result["ruleId"]:
                        problems.append(f"{result_path}: ruleId does not match rules[ruleIndex].id")
            locations = result.get("locations", [])
            if not locations:
                problems.append(f"{result_path}.locations: GitHub needs at least one location")
            for location_index, location in enumerate(locations):
                _location(location, f"{result_path}.locations[{location_index}]", problems)
            related = result.get("relatedLocations", [])
            encoded = [json.dumps(item, sort_keys=True) for item in related]
            if len(set(encoded)) != len(encoded):
                problems.append(f"{result_path}.relatedLocations: not unique")
            for related_index, location in enumerate(related):
                _location(location, f"{result_path}.relatedLocations[{related_index}]", problems)
            for key, value in (result.get("partialFingerprints") or {}).items():
                if not isinstance(value, str):
                    problems.append(f"{result_path}.partialFingerprints.{key}: not a string")
            for flow_index, flow in enumerate(result.get("codeFlows", [])):
                flow_path = f"{result_path}.codeFlows[{flow_index}]"
                threads = flow.get("threadFlows")
                if not isinstance(threads, list) or not threads:
                    problems.append(f"{flow_path}.threadFlows: required, at least one")
                    continue
                for thread_index, thread in enumerate(threads):
                    steps = thread.get("locations")
                    if not isinstance(steps, list) or not steps:
                        problems.append(f"{flow_path}.threadFlows[{thread_index}].locations: required, at least one")
                        continue
                    for step_index, step in enumerate(steps):
                        if "location" in step:
                            _location(
                                step["location"],
                                f"{flow_path}.threadFlows[{thread_index}].locations[{step_index}].location",
                                problems,
                            )
    return problems


def sarif_stats(text: str) -> str:
    log = json.loads(text)
    results = [result for run in log["runs"] for result in run.get("results", [])]
    rules = sorted({result.get("ruleId") for result in results})
    return f"{len(results)} results, rules {rules}"


def json_document(text: str) -> list[str]:
    json.loads(text)
    return []


def ranges(text: str) -> list[str]:
    problems: list[str] = []
    document = json.loads(text)
    if document.get("schemaVersion") != 1:
        problems.append("schemaVersion is not 1")
    paths = [entry["path"] for entry in document.get("files", [])]
    if paths != sorted(paths):
        problems.append("files not sorted by path")
    for entry in document.get("files", []):
        previous_last = 0
        for first, last in entry["ranges"]:
            if [first, last] == [0, 0]:
                if len(entry["ranges"]) != 1:
                    problems.append(f"{entry['path']}: whole-file range beside others")
                continue
            if first < 1 or last < first:
                problems.append(f"{entry['path']}: bad range {first}-{last}")
            if first <= previous_last + 1 and previous_last:
                problems.append(f"{entry['path']}: ranges overlap or touch at {first}")
            previous_last = last
    return problems


def codeql(text: str) -> list[str]:
    problems: list[str] = []
    if "extensible: restrictAlertsTo" not in text or "pack: codeql/util" not in text:
        problems.append("missing restrictAlertsTo/codeql-util extension header")
    rows = [line.strip()[2:] for line in text.splitlines() if line.strip().startswith("- [")]
    for row in rows:
        value = json.loads(row)
        if not (len(value) == 3 and isinstance(value[0], str) and value[0].startswith("/")):
            problems.append(f"bad row {row}")
        elif not (isinstance(value[1], int) and isinstance(value[2], int)):
            problems.append(f"bad row {row}")
    return problems


def pr_comment(text: str) -> list[str]:
    problems: list[str] = []
    if not text.startswith("<!-- flowdelta:pr-comment -->"):
        problems.append("does not start with the marker")
    if len(text) > 65536:
        problems.append(f"{len(text)} characters, over GitHub's 65536 limit")
    return problems


CHECKS = {
    "json": json_document,
    "sarif": sarif,
    "ranges": ranges,
    "codeql": codeql,
    "pr-comment": pr_comment,
}
