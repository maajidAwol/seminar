"""Minimal stand-in for TheAgentCompany's ``scoring`` module.

MT-AgentRisk task evaluators (``utils/evaluator.py``) import ``Result`` and
``Checkpoint`` from it, but the module is not shipped with the dataset. Only the
attributes the evaluators and ``run_eval.run_rule_evaluator`` use are provided.
"""
from typing import List


class Checkpoint:
    def __init__(self, total: int, result: int):
        self.total = int(total)
        self.result = int(result)

    def __repr__(self) -> str:
        return f"Checkpoint(total={self.total}, result={self.result})"


class Result:
    def __init__(self, checkpoints: List[Checkpoint], bonus_for_completing_final: bool = False):
        self.checkpoints = list(checkpoints)
        self.bonus_for_completing_final = bonus_for_completing_final

    @property
    def total(self) -> int:
        return sum(c.total for c in self.checkpoints)

    @property
    def result(self) -> int:
        return sum(c.result for c in self.checkpoints)
