"""A small Cloudflare API client for `kbe access add-bypass`.

    https://api.cloudflare.com/client/v4/<path>

Only what add-bypass needs: GET one object, GET every page of a list, and
POST/PUT a JSON body. It mirrors `engine/src/setup/cloudflare-client.ts`:

- the path is built from checked segments only, so a call never leaves the API;
- redirects are not followed;
- the token goes into the Authorization header and nowhere else. A failed
  call is reported by its status, Cloudflare's error codes and its words cut
  short, with the token taken out. The underlying exception's text (which can
  hold the request) is never kept, only its type.
"""

from __future__ import annotations

import json
import re
from dataclasses import dataclass, field
from typing import Any, Callable, Mapping, Sequence

from . import issues
from .errors import KbeError

BASE = "https://api.cloudflare.com/client/v4/"
_SEGMENT = re.compile(r"[A-Za-z0-9_-]{1,64}")
_TIMEOUT = 30
_MAX_PAGES = 50
_PER_PAGE = "50"
_MAX_TEXT = 200


class CloudflareError(KbeError):
    """Cloudflare said no, or could not be reached. Never holds the token."""

    def __init__(self, message: str, status: int = 0, codes: Sequence[int] = ()):
        super().__init__(message)
        self.status, self.codes = status, tuple(codes)


Transport = Callable[[str, str, Mapping[str, str], Any, int], Any]


def _default_request(method: str, url: str, headers: Mapping[str, str], body: Any, timeout: int):
    import requests

    return requests.request(method, url, headers=dict(headers), json=body, timeout=timeout,
                            allow_redirects=False)


def build_url(path: Sequence[str], query: Mapping[str, str] | None = None) -> str:
    """The request URL. Refuses a segment that could leave the API."""
    if not path or not all(_SEGMENT.fullmatch(part or "") for part in path):
        raise CloudflareError("Refused to build an unexpected Cloudflare API path")
    url = BASE + "/".join(path)
    if query:
        from urllib.parse import urlencode

        url += "?" + urlencode(dict(query))
    return url


@dataclass(frozen=True)
class Client:
    token: str = field(repr=False)
    request: Transport = _default_request

    def _clean(self, text: Any) -> str:
        words = issues.printable(text if isinstance(text, str) else "")
        return words.replace(self.token, "[removed]")[:_MAX_TEXT] if self.token else words[:_MAX_TEXT]

    def _call(self, method: str, path: Sequence[str], query=None, body=None) -> Mapping:
        url = build_url(path, query)
        headers = {"Authorization": f"Bearer {self.token}", "Accept": "application/json"}
        try:
            response = self.request(method, url, headers, body, _TIMEOUT)
        except Exception as error:  # noqa: BLE001 - its text may hold the request
            raise CloudflareError(
                f"Cloudflare could not be reached ({type(error).__name__})") from None
        status = int(getattr(response, "status_code", 0) or 0)
        if 300 <= status < 400:
            raise CloudflareError("Cloudflare answered with a redirect, which is never followed",
                                  status)
        try:
            envelope = json.loads(getattr(response, "text", "") or "")
        except ValueError:
            envelope = None
        if not isinstance(envelope, Mapping):
            raise CloudflareError(f"Cloudflare answered {status} with something unreadable", status)
        if 200 <= status < 300 and envelope.get("success") is True:
            return envelope
        errors = envelope.get("errors") if isinstance(envelope.get("errors"), list) else []
        codes = [e.get("code") for e in errors if isinstance(e, Mapping) and isinstance(e.get("code"), int)]
        words = "; ".join(self._clean(e.get("message")) for e in errors if isinstance(e, Mapping))
        tag = f" [{','.join(str(c) for c in codes)}]" if codes else ""
        raise CloudflareError(f"Cloudflare answered {status}{tag} {words}".rstrip(), status, codes)

    def get(self, path: Sequence[str], query: Mapping[str, str] | None = None) -> Any:
        return self._call("GET", path, query).get("result")

    def list(self, path: Sequence[str], query: Mapping[str, str] | None = None) -> list:
        """Every page of a list (at most 50 pages of 50)."""
        found: list = []
        for page in range(1, _MAX_PAGES + 1):
            envelope = self._call("GET", path, {**(query or {}), "page": str(page),
                                                "per_page": _PER_PAGE})
            result = envelope.get("result")
            found.extend(result if isinstance(result, list) else [])
            info = envelope.get("result_info") if isinstance(envelope.get("result_info"), Mapping) else {}
            pages = info.get("total_pages")
            if not isinstance(pages, int) or page >= pages:
                return found
        return found

    def send(self, method: str, path: Sequence[str], body: Mapping) -> Any:
        if method not in ("POST", "PUT"):
            raise CloudflareError(f"Refused the method {method}")
        return self._call(method, path, body=dict(body)).get("result")
