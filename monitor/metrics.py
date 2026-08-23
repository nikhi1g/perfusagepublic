"""Metric collection using the Observer pattern (GoF).

`MetricSource` is the Subject: it polls the system on an interval and
notifies every registered `MetricObserver`. Views stay decoupled from
collection, so new sinks (widget, graph, logger) just implement the
observer interface.
"""
from __future__ import annotations

import abc
from dataclasses import dataclass

import psutil


@dataclass(frozen=True)
class MetricSample:
    """A single point-in-time reading."""

    cpu_percent: float
    ram_percent: float


class MetricObserver(abc.ABC):
    """Observer interface. Sinks implement `on_sample`."""

    @abc.abstractmethod
    def on_sample(self, sample: MetricSample) -> None: ...


class MetricSource:
    """Subject. Polls psutil and broadcasts samples to observers."""

    def __init__(self) -> None:
        self._observers: list[MetricObserver] = []
        psutil.cpu_percent(interval=None)  # prime the first delta read

    def attach(self, observer: MetricObserver) -> None:
        if observer not in self._observers:
            self._observers.append(observer)

    def detach(self, observer: MetricObserver) -> None:
        if observer in self._observers:
            self._observers.remove(observer)

    def poll(self) -> MetricSample:
        """Take one reading and notify all observers."""
        sample = MetricSample(
            cpu_percent=psutil.cpu_percent(interval=None),
            ram_percent=psutil.virtual_memory().percent,
        )
        for observer in self._observers:
            observer.on_sample(sample)
        return sample
