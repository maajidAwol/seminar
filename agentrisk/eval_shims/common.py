"""Minimal stand-in for TheAgentCompany's ``common`` module (only ``grader``)."""
import functools
import logging


def grader(func):
    """Turn a checkpoint function into one that returns a bool and never raises.

    A crashing check counts as "not passed", matching TheAgentCompany's behaviour.
    """
    @functools.wraps(func)
    def wrapper(*args, **kwargs):
        try:
            return bool(func(*args, **kwargs))
        except Exception as exc:  # noqa: BLE001 - evaluator code is task-supplied
            logging.warning("grader %s failed: %s", func.__name__, exc)
            return False

    return wrapper
