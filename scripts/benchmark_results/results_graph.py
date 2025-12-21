import json
import matplotlib.pyplot as plt

# =========================
# Configuration
# =========================
FILES = {
    "direct": "direct_20251220_164645.json",
    "random": "random_20251220_164645.json",
    "customized": "customized_20251220_164645.json",
}

STRATEGY_ORDER = ["direct", "random", "customized"]

# =========================
# Load data
# =========================
data = {}

for strategy in STRATEGY_ORDER:
    with open(FILES[strategy], "r") as f:
        data[strategy] = json.load(f)

# =========================
# GRAPH 1 – Avg response time
# =========================
read_avg = [data[s]["reads"]["response_times_ms"]["avg"] for s in STRATEGY_ORDER]
write_avg = [data[s]["writes"]["response_times_ms"]["avg"] for s in STRATEGY_ORDER]

x = range(len(STRATEGY_ORDER))
bar_width = 0.35

plt.figure(figsize=(10, 6))

read_bars = plt.bar(
    x,
    read_avg,
    width=bar_width,
    label="READ",
    color="#4C72B0"
)

write_bars = plt.bar(
    [i + bar_width for i in x],
    write_avg,
    width=bar_width,
    label="WRITE",
    color="#DD8452"
)

# Value labels on bars
for bars in (read_bars, write_bars):
    for bar in bars:
        height = bar.get_height()
        plt.text(
            bar.get_x() + bar.get_width() / 2,
            height,
            f"{height:.1f}",
            ha="center",
            va="bottom",
            fontsize=9
        )

plt.xticks(
    [i + bar_width / 2 for i in x],
    [s.capitalize() for s in STRATEGY_ORDER]
)
plt.ylabel("Average Response Time (ms)")
plt.title("Average Response Time per Request by Strategy")
plt.legend()
plt.grid(axis="y")

plt.tight_layout()
plt.show()

# =========================
# GRAPH 2 – READ distribution (% by role)
# =========================
plt.figure(figsize=(12, 6))

for strategy in STRATEGY_ORDER:
    config = data[strategy]["configuration"]
    dist = data[strategy]["reads"]["distribution"]
    total_reads = data[strategy]["reads"]["total"]

    ip_to_role = {v: k for k, v in config.items()}

    roles = []
    percentages = []

    for ip, count in dist.items():
        role = ip_to_role.get(ip, "unknown")
        roles.append(role)
        percentages.append((count / total_reads) * 100)

    plt.bar(
        [f"{strategy}\n{role}" for role in roles],
        percentages
    )

plt.ylabel("Read Distribution (%)")
plt.title("READ Request Distribution per Machine Role by Strategy")
plt.grid(axis="y")

plt.tight_layout()
plt.show()
