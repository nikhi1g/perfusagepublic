"""Entry point. Wires the metric Subject to the widget Observer."""
from monitor import DesktopWidget, MetricSource


def main() -> None:
    source = MetricSource()
    widget = DesktopWidget(source)
    widget.run()


if __name__ == "__main__":
    main()
