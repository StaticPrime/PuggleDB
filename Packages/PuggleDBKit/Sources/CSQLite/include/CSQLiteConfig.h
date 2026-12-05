#ifndef CSQLITE_CONFIG_H
#define CSQLITE_CONFIG_H

#include "sqlite3.h"

// Swift can't call C functions with variable arguments, so the one `sqlite3_db_config` setting PuggleDB changes has a
// function of its own: whether statements collect their scan status (`SQLITE_DBCONFIG_STMT_SCANSTATUS`). Returns
// SQLite's result code; `onOff` is 1, 0, or -1 to leave it, and the setting after the call goes into `current`.
static inline int csqlite_db_config_stmt_scanstatus(sqlite3 *db, int onOff, int *current) {
    return sqlite3_db_config(db, SQLITE_DBCONFIG_STMT_SCANSTATUS, onOff, current);
}

#endif
