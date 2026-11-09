
# --- extra digging for the report
nix = [x for x in f if x["source"] == "nix-closure"]
arch = [x for x in nix if x["services_total"] <= 20 and x["services"] and all(s.startswith("archive-") for s in x["services"])]
other = [x for x in nix if x not in arch]
print()
print("nix-closure findings: %d, archive-* only: %d, everything else: %d" % (len(nix), len(arch), len(other)))
print("  non-archive actionable by package:", collections.Counter(x["package"] for x in other if x["status"] == "actionable").most_common(15))
print("  non-archive Critical/High actionable:", [(x["package"], x["installed_version"], x["cve"], x["severity"], x["service"], x["fixed_version"]) for x in other if x["status"] == "actionable" and x["severity"] in ("Critical", "High")][:25])
print("  system-only findings:", collections.Counter(x["package"] for x in nix if x["service"] == "system").most_common(10))
print("  service labels:", collections.Counter(x["service"] for x in nix).most_common(8))
lk = [x for x in f if x["source"] == "lock"]
print("lock findings:", collections.Counter((x["package"], x["severity"]) for x in lk).most_common(12))
print("lock dev_only:", sum(1 for x in lk if x["dev_only"]), " with deployed_version:", sum(1 for x in lk if x.get("deployed_version")))
dk = [x for x in f if x["source"] == "docker-image"]
print("docker findings: %d over %d images; with kev: %d" % (len(dk), len({x["image"] for x in dk}), sum(1 for x in dk if x["kev"])))
print("eol images:", [(r, i["eol_distro"][:80]) for r, i in imgs.items() if i.get("eol_distro")])
print("images with the most fixable crit/high:", sorted(((i["fixable_counts"].get("Critical", 0) + i["fixable_counts"].get("High", 0), r[:50]) for r, i in imgs.items()), reverse=True)[:6])
print("distinct image distros:", collections.Counter(i["distro"] for i in imgs.values()).most_common(12))
