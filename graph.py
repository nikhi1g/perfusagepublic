import psutil
import matplotlib.pyplot as plt
import matplotlib.animation as animation
from collections import deque

WINDOW = 60  # seconds of history

cpu_data = deque([0.0] * WINDOW, maxlen=WINDOW)
ram_data = deque([0.0] * WINDOW, maxlen=WINDOW)
xs = list(range(-WINDOW + 1, 1))

fig, (ax_cpu, ax_ram) = plt.subplots(2, 1, figsize=(10, 6))
fig.patch.set_facecolor("#0d1117")
for ax in (ax_cpu, ax_ram):
    ax.set_facecolor("#161b22")
    ax.tick_params(colors="#c9d1d9")
    ax.spines[:].set_color("#30363d")

line_cpu, = ax_cpu.plot(xs, list(cpu_data), color="#58a6ff", linewidth=1.5)
fill_cpu = ax_cpu.fill_between(xs, list(cpu_data), alpha=0.2, color="#58a6ff")

line_ram, = ax_ram.plot(xs, list(ram_data), color="#3fb950", linewidth=1.5)
fill_ram = ax_ram.fill_between(xs, list(ram_data), alpha=0.2, color="#3fb950")

for ax, label in ((ax_cpu, "CPU %"), (ax_ram, "RAM %")):
    ax.set_xlim(-WINDOW + 1, 0)
    ax.set_ylim(0, 100)
    ax.set_ylabel(label, color="#c9d1d9")
    ax.yaxis.set_label_position("right")
    ax.yaxis.tick_right()
    ax.grid(True, color="#21262d", linewidth=0.5)

ax_cpu.set_title("Live System Monitor", color="#c9d1d9", pad=10)
ax_ram.set_xlabel("seconds ago", color="#8b949e")
fig.tight_layout(pad=2)

title_cpu = ax_cpu.text(0.01, 0.88, "", transform=ax_cpu.transAxes,
                         color="#58a6ff", fontsize=13, fontweight="bold")
title_ram = ax_ram.text(0.01, 0.88, "", transform=ax_ram.transAxes,
                         color="#3fb950", fontsize=13, fontweight="bold")

def update(_):
    global fill_cpu, fill_ram
    cpu_data.append(psutil.cpu_percent(interval=None))
    ram_data.append(psutil.virtual_memory().percent)

    y_cpu = list(cpu_data)
    y_ram = list(ram_data)

    line_cpu.set_ydata(y_cpu)
    line_ram.set_ydata(y_ram)

    fill_cpu.remove()
    fill_ram.remove()
    fill_cpu = ax_cpu.fill_between(xs, y_cpu, alpha=0.2, color="#58a6ff")
    fill_ram = ax_ram.fill_between(xs, y_ram, alpha=0.2, color="#3fb950")

    title_cpu.set_text(f"CPU  {y_cpu[-1]:.1f}%")
    title_ram.set_text(f"RAM  {y_ram[-1]:.1f}%")

    return line_cpu, line_ram

psutil.cpu_percent(interval=None)  # prime the first reading
ani = animation.FuncAnimation(fig, update, interval=1000, blit=False, cache_frame_data=False)
plt.show()
