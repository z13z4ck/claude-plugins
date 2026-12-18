#!/usr/bin/env python3
"""threat-crew broker profile "pefile": a PE summary through the pefile
library (when installed), run by broker.py inside its sandbox. Static only."""
import sys

import pefile  # not stdlib: the profile is listed as installed only when this imports

pe = pefile.PE(sys.argv[1], fast_load=False)
print(pe.dump_info()[:1500000])
