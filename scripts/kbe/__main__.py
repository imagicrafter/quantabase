"""`python -m kbe` entry point (old name; use `python -m qbe`)."""

import sys

from .cli import main

if __name__ == "__main__":
    print("kbe was renamed to qbe; use `python -m qbe`. Running it for you.", file=sys.stderr)
    sys.exit(main())
