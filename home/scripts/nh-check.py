#!/usr/bin/env python3
"""Audit NixOS/Home Manager closures for insecure packages and manage CVE policy."""

from __future__ import annotations

import argparse
import datetime as dt
import http.client
import json
import math
import os
import re
import socket
import subprocess
import sys
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

AUDIT_TRACE_PREFIX = "trace: NH_CHECK_INSECURE:"
DEFAULT_MAX_CVSS = 7.0
HTTP_TIMEOUT_SEC = 12
USER_AGENT = "nh-check/1.0 (NixOS CVE policy auditor)"

CVSS3_METRICS: dict[str, dict[str, float]] = {
    "AV": {"N": 0.85, "A": 0.62, "L": 0.55, "P": 0.20},
    "AC": {"L": 0.77, "H": 0.44},
    "UI": {"N": 0.85, "R": 0.62},
    "C": {"N": 0.00, "L": 0.22, "H": 0.56},
    "I": {"N": 0.00, "L": 0.22, "H": 0.56},
    "A": {"N": 0.00, "L": 0.22, "H": 0.56},
}
CVSS3_PR_UNCHANGED = {"N": 0.85, "L": 0.62, "H": 0.27}
CVSS3_PR_CHANGED = {"N": 0.85, "L": 0.68, "H": 0.50}

BOILERPLATE_DRV_PREFIXES = (
    "nixos-system-",
    "system-path",
    "home-manager-generation",
    "home-manager-path",
    "user-environment",
    "etc",
    "activate",
)


@dataclass(frozen=True)
class InsecureFinding:
    """Single insecure package observation from Nix evaluation."""

    package: str
    version: str
    name: str
    vulns: tuple[str, ...]
    target_label: str


@dataclass
class TargetAuditResult:
    """Evaluation result for one flake output target."""

    label: str
    attr: str
    is_nixos: bool
    ok: bool
    drv_path: str | None = None
    findings: list[InsecureFinding] = field(default_factory=list)
    error_text: str = ""


@dataclass
class VulnMetadata:
    """External vulnerability metadata fetched from OSV/NVD."""

    vuln_id: str
    cvss: float | None
    severity: str
    summary: str
    source: str


def cvss_severity_from_score(score: float | None) -> str:
    """Map numeric CVSS score to qualitative severity."""
    if score is None:
        return "UNKNOWN"
    if score == 0.0:
        return "NONE"
    if score < 4.0:
        return "LOW"
    if score < 7.0:
        return "MEDIUM"
    if score < 9.0:
        return "HIGH"
    return "CRITICAL"


def compute_cvss3_base_score(vector: str) -> float | None:
    """Compute CVSS v3.0/v3.1 base score from a vector string."""
    if not vector.startswith("CVSS:3."):
        return None
    parts: dict[str, str] = {}
    for token in vector.split("/")[1:]:
        if ":" in token:
            k, v = token.split(":", 1)
            parts[k] = v

    try:
        scope = parts["S"]
        av = CVSS3_METRICS["AV"][parts["AV"]]
        ac = CVSS3_METRICS["AC"][parts["AC"]]
        ui = CVSS3_METRICS["UI"][parts["UI"]]
        pr_map = CVSS3_PR_CHANGED if scope == "C" else CVSS3_PR_UNCHANGED
        pr = pr_map[parts["PR"]]
        c = CVSS3_METRICS["C"][parts["C"]]
        i = CVSS3_METRICS["I"][parts["I"]]
        a = CVSS3_METRICS["A"][parts["A"]]
    except KeyError:
        return None

    iss = 1.0 - ((1.0 - c) * (1.0 - i) * (1.0 - a))
    if scope == "U":
        impact = 6.42 * iss
    else:
        impact = 7.52 * (iss - 0.029) - 3.25 * ((iss - 0.02) ** 15)

    if impact <= 0:
        return 0.0

    exploitability = 8.22 * av * ac * pr * ui
    raw = min(impact + exploitability, 10.0) if scope == "U" else min(1.08 * (impact + exploitability), 10.0)
    return math.ceil(round(raw * 100000) / 10000.0) / 10.0


def fetch_json(url: str) -> dict[str, Any] | None:
    """Perform a GET request and decode JSON, returning None on HTTP/network errors."""
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_SEC) as resp:
            parsed = json.loads(resp.read().decode("utf-8"))
            return parsed if isinstance(parsed, dict) else None
    except (
        urllib.error.URLError,
        http.client.HTTPException,
        OSError,
        TimeoutError,
        json.JSONDecodeError,
        UnicodeDecodeError,
    ):
        return None


def parse_osv_vuln(vuln_id: str, data: dict[str, Any]) -> VulnMetadata:
    """Extract score, severity, and summary from an OSV response."""
    raw_text = (data.get("summary") or data.get("details") or "").strip()
    summary = raw_text.splitlines()[0] if raw_text else ""
    score: float | None = None

    for sev in data.get("severity") or []:
        raw_score = str(sev.get("score") or "")
        computed = compute_cvss3_base_score(raw_score)
        if computed is not None:
            score = max(score, computed) if score is not None else computed

    db_spec = data.get("database_specific") or {}
    if score is None and isinstance(db_spec.get("cvss"), dict):
        raw = db_spec["cvss"].get("score")
        if isinstance(raw, (int, float)):
            score = float(raw)

    sev_label = str(db_spec.get("severity") or "").upper()
    if score is not None:
        sev_label = cvss_severity_from_score(score)
    elif sev_label not in {"LOW", "MEDIUM", "MODERATE", "HIGH", "CRITICAL"}:
        sev_label = "UNKNOWN"
    elif sev_label == "MODERATE":
        sev_label = "MEDIUM"

    return VulnMetadata(
        vuln_id=vuln_id,
        cvss=score,
        severity=sev_label,
        summary=summary[:240],
        source="OSV",
    )


def fetch_nvd_vuln(vuln_id: str) -> VulnMetadata | None:
    """Fetch vulnerability metadata from NVD API 2.0 for a CVE ID."""
    if not vuln_id.upper().startswith("CVE-"):
        return None
    data = fetch_json(f"https://services.nvd.nist.gov/rest/json/cves/2.0?cveId={vuln_id}")
    if not data:
        return None
    vulns = data.get("vulnerabilities") or []
    if not vulns:
        return None

    cve_obj = vulns[0].get("cve") or {}
    metrics = cve_obj.get("metrics") or {}
    score: float | None = None
    severity = "UNKNOWN"

    for key in ("cvssMetricV40", "cvssMetricV31", "cvssMetricV30", "cvssMetricV2"):
        entries = metrics.get(key) or []
        if entries:
            cvss_data = entries[0].get("cvssData") or {}
            raw_score = cvss_data.get("baseScore")
            if isinstance(raw_score, (int, float)):
                score = float(raw_score)
            raw_sev = str(cvss_data.get("baseSeverity") or entries[0].get("baseSeverity") or "").upper()
            severity = raw_sev or cvss_severity_from_score(score)
            break

    summary = ""
    for desc in cve_obj.get("descriptions") or []:
        if desc.get("lang") == "en":
            summary = str(desc.get("value") or "").strip().replace("\n", " ")
            break

    return VulnMetadata(
        vuln_id=vuln_id,
        cvss=score,
        severity=severity,
        summary=summary[:240],
        source="NVD",
    )


def fetch_vuln_metadata(vuln_id: str, cache: dict[str, VulnMetadata]) -> VulnMetadata:
    """Resolve vulnerability metadata via OSV and NVD with in-memory caching."""
    if vuln_id in cache:
        return cache[vuln_id]

    is_advisory = bool(re.match(r"^(CVE-\d{4}-\d+|GHSA-[a-z0-9-]+)$", vuln_id, re.IGNORECASE))
    if not is_advisory:
        meta = VulnMetadata(
            vuln_id=vuln_id,
            cvss=None,
            severity="UNKNOWN",
            summary="Нестандартная запись knownVulnerabilities (не CVE/GHSA)",
            source="nixpkgs",
        )
        cache[vuln_id] = meta
        return meta

    osv_meta: VulnMetadata | None = None
    osv_data = fetch_json(f"https://api.osv.dev/v1/vulns/{vuln_id}")
    if osv_data:
        osv_meta = parse_osv_vuln(vuln_id, osv_data)
        if osv_meta.cvss is not None:
            cache[vuln_id] = osv_meta
            return osv_meta

    nvd_meta = fetch_nvd_vuln(vuln_id)
    if nvd_meta:
        if not nvd_meta.summary and osv_meta and osv_meta.summary:
            nvd_meta.summary = osv_meta.summary
        cache[vuln_id] = nvd_meta
        return nvd_meta

    if osv_meta:
        cache[vuln_id] = osv_meta
        return osv_meta

    meta = VulnMetadata(
        vuln_id=vuln_id,
        cvss=None,
        severity="UNKNOWN",
        summary="Не удалось получить данные из OSV/NVD (сеть или новая CVE без оценки)",
        source="none",
    )
    cache[vuln_id] = meta
    return meta


def resolve_repo_dir(cli_flake: str | None) -> Path:
    """Resolve flake repository root path."""
    candidates = [
        cli_flake,
        os.environ.get("NH_FLAKE"),
        str(Path.home() / ".nix-config"),
        str(Path.cwd()),
    ]
    for raw in candidates:
        if not raw:
            continue
        p = Path(os.path.expandvars(os.path.expanduser(raw))).resolve()
        if (p / "flake.nix").is_file():
            return p
    raise FileNotFoundError("Не найден flake.nix (укажите --flake или проверьте NH_FLAKE)")


def run_cmd(cmd: list[str], env: dict[str, str] | None = None, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
    """Run subprocess and capture UTF-8 output."""
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    return subprocess.run(cmd, env=merged_env, cwd=cwd, text=True, capture_output=True)


def audit_target(repo_dir: Path, label: str, attr: str, is_nixos: bool) -> TargetAuditResult:
    """Evaluate a flake target with NH_CHECK_AUDIT=1 to collect all insecure packages."""
    clean_env = os.environ.copy()
    clean_env.pop("NIXPKGS_ALLOW_INSECURE", None)
    clean_env["NH_CHECK_AUDIT"] = "1"

    proc = subprocess.run(
        ["nix", "eval", "--impure", "--raw", f"{repo_dir}#{attr}"],
        env=clean_env,
        text=True,
        capture_output=True,
    )

    findings: list[InsecureFinding] = []
    seen: set[tuple[str, str, tuple[str, ...]]] = set()
    non_trace_lines: list[str] = []

    for line in proc.stderr.splitlines():
        if line.startswith(AUDIT_TRACE_PREFIX):
            payload = line[len(AUDIT_TRACE_PREFIX) :]
            try:
                obj = json.loads(payload)
            except json.JSONDecodeError:
                continue
            pkg = str(obj.get("package") or "")
            ver = str(obj.get("version") or "")
            name = str(obj.get("name") or pkg)
            vulns = tuple(str(v) for v in (obj.get("vulns") or []))
            key = (pkg, ver, vulns)
            if key not in seen and vulns:
                seen.add(key)
                findings.append(
                    InsecureFinding(
                        package=pkg,
                        version=ver,
                        name=name,
                        vulns=vulns,
                        target_label=label,
                    )
                )
        else:
            non_trace_lines.append(line)

    drv_path = proc.stdout.strip() if proc.returncode == 0 and proc.stdout.strip().startswith("/nix/store/") else None
    return TargetAuditResult(
        label=label,
        attr=attr,
        is_nixos=is_nixos,
        ok=(proc.returncode == 0),
        drv_path=drv_path,
        findings=findings,
        error_text="\n".join(non_trace_lines).strip(),
    )


def get_closure_drvs(root_drv: str) -> list[str]:
    """List all derivation paths in the closure of root_drv."""
    proc = run_cmd(["nix-store", "-qR", root_drv])
    if proc.returncode != 0:
        return []
    return [line.strip() for line in proc.stdout.splitlines() if line.strip()]


def drv_display_name(drv_path: str) -> str:
    """Strip store hash prefix and .drv suffix from a derivation path."""
    base = Path(drv_path).name
    if base.endswith(".drv"):
        base = base[:-4]
    if len(base) > 33 and base[32] == "-":
        return base[33:]
    return base


def extract_pulled_by(root_drv: str, vuln_drv: str) -> list[str]:
    """Identify meaningful top-level packages pulling in vuln_drv via nix why-depends."""
    proc = run_cmd(["nix", "why-depends", "--derivation", root_drv, vuln_drv])
    if proc.returncode != 0:
        return []

    pulled: list[str] = []
    seen: set[str] = set()
    store_drv_re = re.compile(r"/nix/store/[a-z0-9]{32}-[^\s:…]+?\.drv")
    for line in proc.stdout.splitlines():
        for target_drv in store_drv_re.findall(line):
            if target_drv == vuln_drv:
                continue
            name = drv_display_name(target_drv)
            if name.startswith(BOILERPLATE_DRV_PREFIXES):
                continue
            if name not in seen:
                seen.add(name)
                pulled.append(name)

    if not pulled:
        pulled.append(drv_display_name(root_drv))
    return pulled[:4]


def find_dependent_systemd_services(closure_drvs: list[str], vuln_drv: str) -> list[str]:
    """Find NixOS systemd service units in the closure that depend on vuln_drv."""
    unit_drvs = {
        d: drv_display_name(d)
        for d in closure_drvs
        if Path(d).name.endswith(".service.drv") and "-unit-" in Path(d).name
    }
    if not unit_drvs:
        return []

    proc = run_cmd(["nix-store", "-q", "--referrers-closure", vuln_drv])
    if proc.returncode != 0:
        return ["<не удалось проверить systemd-зависимости>"]

    referrers = {line.strip() for line in proc.stdout.splitlines() if line.strip()}
    services: list[str] = []
    for drv, disp in unit_drvs.items():
        if drv in referrers:
            svc_name = disp[5:] if disp.startswith("unit-") else disp
            services.append(svc_name)
    return sorted(set(services))


def analyze_context(
    targets: list[TargetAuditResult],
    closures_by_target: dict[str, list[str]],
    finding_name: str,
) -> tuple[list[str], list[str]]:
    """Collect pulled_by chains and dependent systemd services across evaluated targets."""
    pulled_by: list[str] = []
    systemd_services: list[str] = []

    for target in targets:
        if not target.ok or not target.drv_path:
            continue
        closure = closures_by_target.get(target.label, [])
        matching_drvs = [d for d in closure if drv_display_name(d) == finding_name]
        for vdrv in matching_drvs:
            for item in extract_pulled_by(target.drv_path, vdrv):
                if item not in pulled_by:
                    pulled_by.append(item)
            if target.is_nixos:
                for svc in find_dependent_systemd_services(closure, vdrv):
                    if svc not in systemd_services:
                        systemd_services.append(svc)

    return pulled_by, sorted(systemd_services)


def load_policy(policy_path: Path) -> dict[str, Any]:
    """Load insecure-cves.json policy file."""
    if not policy_path.exists():
        return {"allowed": []}
    with policy_path.open("r", encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict) or not isinstance(data.get("allowed"), list):
        raise ValueError(f"Некорректный формат файла политики: {policy_path}")
    return data


def save_policy(policy_path: Path, entries: list[dict[str, Any]]) -> None:
    """Write deterministically sorted policy file."""
    sorted_entries = sorted(entries, key=lambda e: (str(e.get("package", "")), str(e.get("cve", ""))))
    payload = {"allowed": sorted_entries}
    policy_path.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def ensure_git_tracked(repo_dir: Path, rel_path: str) -> None:
    """Ensure new policy file is tracked by Git so Nix Flakes includes it."""
    if not (repo_dir / ".git").exists():
        return
    check = run_cmd(["git", "ls-files", "--error-unmatch", rel_path], cwd=repo_dir)
    if check.returncode != 0:
        run_cmd(["git", "add", "-N", rel_path], cwd=repo_dir)


def prompt_user_approval() -> bool:
    """Ask user interactively whether to allow a risky vulnerability."""
    if not sys.stdin.isatty():
        return False
    try:
        answer = input("  Разрешить эту CVE в insecure-cves.json? [y/N]: ").strip().lower()
    except (EOFError, KeyboardInterrupt):
        print()
        return False
    return answer in {"y", "yes", "д", "да"}


def print_finding_report(
    finding: InsecureFinding,
    vuln_metas: list[VulnMetadata],
    pulled_by: list[str],
    systemd_services: list[str],
    reasons: list[str],
    nixos_evaluated: bool,
) -> None:
    """Print detailed contextual report for a vulnerability needing review."""
    print(f"\n[!] Требует внимания: {finding.package} ({finding.version}) [{finding.name}]")
    print(f"    Причина проверки: {', '.join(reasons)}")
    print(f"    Кто тянет в систему: {', '.join(pulled_by) if pulled_by else '(контекст недоступен)'}")
    if systemd_services:
        svc_str = ", ".join(systemd_services)
    elif not nixos_evaluated:
        svc_str = "неизвестно (ошибка оценки NixOS)"
    else:
        svc_str = "нет (локальный пакет)"
    print(f"    Systemd-сервисы: {svc_str}")
    for vm in vuln_metas:
        score_str = f"{vm.cvss:.1f}" if vm.cvss is not None else "N/A"
        print(f"    - {vm.vuln_id}: {vm.severity} (CVSS: {score_str}, источник: {vm.source})")
        if vm.summary:
            print(f"      {vm.summary}")


def main() -> int:
    """Run CVE audit, auto-allow safe local low/medium CVEs, and prune stale entries."""
    parser = argparse.ArgumentParser(description="Аудит CVE для NixOS/Home Manager (nh-check)")
    parser.add_argument("--flake", help="Путь к flake-репозиторию (по умолчанию NH_FLAKE / ~/.nix-config)")
    parser.add_argument("--host", default=socket.gethostname(), help="Имя хоста NixOS (по умолчанию текущий)")
    parser.add_argument("--user", default=os.environ.get("USER", "evgeny"), help="Имя пользователя Home Manager")
    parser.add_argument("--max-cvss", type=float, default=DEFAULT_MAX_CVSS, help="Порог CVSS для авто-допуска (< значения)")
    parser.add_argument("--update", action="store_true", help="Сначала выполнить nix flake update")
    parser.add_argument("--recheck", action="store_true", help="Перепроверить уже разрешённые CVE через API")
    parser.add_argument("--non-interactive", action="store_true", help="Не спрашивать подтверждение вручную")
    parser.add_argument("--dry-run", action="store_true", help="Не изменять insecure-cves.json")
    args = parser.parse_args()

    try:
        repo_dir = resolve_repo_dir(args.flake)
    except FileNotFoundError as exc:
        print(f"Ошибка: {exc}", file=sys.stderr)
        return 1

    policy_path = repo_dir / "insecure-cves.json"
    if not policy_path.exists() and not args.dry_run:
        save_policy(policy_path, [])
    ensure_git_tracked(repo_dir, "insecure-cves.json")

    if args.update:
        print("==> Обновление flake.lock (nix flake update)...")
        upd = subprocess.run(["nix", "flake", "update"], cwd=repo_dir)
        if upd.returncode != 0:
            return upd.returncode

    print(f"==> Аудит небезопасных пакетов для {args.user}@{args.host} в {repo_dir}...")
    targets = [
        audit_target(repo_dir, f"nixos:{args.host}", f'nixosConfigurations."{args.host}".config.system.build.toplevel.drvPath', True),
        audit_target(repo_dir, f"home:{args.user}@{args.host}", f'homeConfigurations."{args.user}@{args.host}".activationPackage.drvPath', False),
    ]

    all_targets_ok = all(t.ok for t in targets)
    closures_by_target: dict[str, list[str]] = {}
    for t in targets:
        status = "OK" if t.ok else "ОШИБКА ОЦЕНКИ (не связана с CVE)"
        print(f"  - {t.label}: {status}, найдено небезопасных пакетов: {len(t.findings)}")
        if t.ok and t.drv_path:
            closures_by_target[t.label] = get_closure_drvs(t.drv_path)
        elif not t.ok and t.error_text:
            tail = "\n".join(t.error_text.splitlines()[-20:])
            print(f"    Детали ошибки {t.label}:\n{tail}")

    existing_policy = load_policy(policy_path)
    existing_map: dict[tuple[str, str], dict[str, Any]] = {
        (str(e["package"]), str(e["cve"])): e for e in existing_policy["allowed"]
    }

    # Group unique findings across targets by (package, name, vulns)
    grouped: dict[tuple[str, str, tuple[str, ...]], InsecureFinding] = {}
    for t in targets:
        for f in t.findings:
            grouped[(f.package, f.name, f.vulns)] = f

    active_pairs: set[tuple[str, str]] = set()
    rejected_pairs: set[tuple[str, str]] = set()
    new_entries: dict[tuple[str, str], dict[str, Any]] = dict(existing_map)
    vuln_cache: dict[str, VulnMetadata] = {}
    blocked = False
    today = dt.date.today().isoformat()

    for finding in grouped.values():
        for vid in finding.vulns:
            active_pairs.add((finding.package, vid))

        unapproved_vids = [
            vid for vid in finding.vulns if args.recheck or (finding.package, vid) not in existing_map
        ]
        if not unapproved_vids:
            continue

        pulled_by, systemd_services = analyze_context(targets, closures_by_target, finding.name)
        metas = [fetch_vuln_metadata(vid, vuln_cache) for vid in unapproved_vids]

        block_reasons: list[str] = []
        if systemd_services:
            block_reasons.append(f"используется в systemd-сервисах ({', '.join(systemd_services)})")
        if not all_targets_ok:
            block_reasons.append("контекст системы оценен не полностью из-за ошибки оценки")

        for vm in metas:
            if vm.cvss is None:
                block_reasons.append(f"{vm.vuln_id}: неизвестный CVSS")
            elif vm.cvss >= args.max_cvss:
                block_reasons.append(f"{vm.vuln_id}: {vm.severity} (CVSS {vm.cvss:.1f} >= {args.max_cvss:.1f})")

        auto_approved = len(block_reasons) == 0
        if auto_approved:
            approved = True
            print(
                f"\n[+] Авто-допуск: {finding.package} ({finding.version})"
                f" — {', '.join(f'{m.vuln_id} [{m.severity} {m.cvss:.1f}]' for m in metas)}"
            )
            print(f"    Кто тянет: {', '.join(pulled_by) if pulled_by else 'пользовательский пакет'}")
        else:
            print_finding_report(
                finding,
                metas,
                pulled_by,
                systemd_services,
                block_reasons,
                nixos_evaluated=targets[0].ok,
            )
            approved = False if args.non_interactive else prompt_user_approval()
            if not approved:
                blocked = True

        if approved:
            for vm in metas:
                pair = (finding.package, vm.vuln_id)
                if pair in rejected_pairs:
                    continue
                reason = (
                    f"Auto-approved: CVSS < {args.max_cvss:.1f} and no active systemd service dependency"
                    if auto_approved
                    else "Manually approved by user after context review"
                )
                new_entries[pair] = {
                    "package": finding.package,
                    "cve": vm.vuln_id,
                    "cvss": vm.cvss,
                    "severity": vm.severity,
                    "pulled_by": pulled_by,
                    "systemd_services": systemd_services,
                    "reason": reason,
                    "added_at": today,
                }
        else:
            for vm in metas:
                pair = (finding.package, vm.vuln_id)
                rejected_pairs.add(pair)
                new_entries.pop(pair, None)

    pruned_count = 0
    if all_targets_ok:
        for key in list(new_entries.keys()):
            if key not in active_pairs:
                del new_entries[key]
                pruned_count += 1
        if pruned_count:
            print(f"\n[-] Автоочистка: удалено устаревших записей из insecure-cves.json: {pruned_count}")
    elif existing_map:
        print("\n[!] Автоочистка пропущена, так как не все цели оценились без ошибок.")

    final_list = list(new_entries.values())
    if not args.dry_run:
        save_policy(policy_path, final_list)
        ensure_git_tracked(repo_dir, "insecure-cves.json")
        print(f"\n==> Политика сохранена в {policy_path} (активных исключений: {len(final_list)})")
    else:
        print(f"\n==> Dry-run: файл {policy_path} не изменялся (активных исключений было бы: {len(final_list)})")

    if blocked:
        print("\nОСТАНОВЛЕНО: есть неподтверждённые или критические уязвимости.")
        return 2
    if not all_targets_ok:
        print("\nВНИМАНИЕ: в конфигурации есть ошибки оценки, не связанные с CVE (см. выше).")
        return 1

    print("\nГотово! Теперь можно безопасно запускать nh-os / nh-home / nh-all.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
