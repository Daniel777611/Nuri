"""Worker-local invalidation of asynchronous reads, not a database lock."""
from weakref import WeakValueDictionary


class _Token:
    pass


class ReadFence:
    """Concurrent work for one account shares a token until invalidated.

    Only in-flight tasks hold strong references; finished reads leave no
    permanent per-account registry on a long-lived worker.
    """

    def __init__(self):
        self._active: WeakValueDictionary[str, _Token] = WeakValueDictionary()

    def start(self, uid: str) -> _Token:
        return self._active.setdefault(uid, _Token())

    def current(self, uid: str, token: _Token) -> bool:
        return self._active.get(uid) is token

    def invalidate(self, uid: str) -> None:
        self._active.pop(uid, None)

    def clear(self) -> None:
        self._active.clear()
