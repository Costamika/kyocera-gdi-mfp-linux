Stage trees written by earlier installers, used by the migration tests.

- v1-b91ae51: the installer at commit b91ae51 (manifest without header, plain
  paths, backup index in restore.list, pointer in last-backup).
- v2-fd4a123: the installer at commit fd4a123 (manifest v2 with typed records).

Both were produced with STAGE_ROOT and stub archives; kyocera.conf was
pre-existing ("ORIG") and dll.conf listed "other" before install.
