# Point the integration tests at the servers from docker-compose.yml.
# Usage: source scripts/integration-env.sh
export TEST_PG_HOST=127.0.0.1 TEST_PG_PORT=55432 TEST_PG_USER=postgres TEST_PG_PASS=dbkonn TEST_PG_DB=dbkonn_test
export TEST_MYSQL_HOST=127.0.0.1 TEST_MYSQL_PORT=53306 TEST_MYSQL_USER=root TEST_MYSQL_PASS=dbkonn TEST_MYSQL_DB=dbkonn_test
export TEST_MSSQL_HOST=127.0.0.1 TEST_MSSQL_PORT=51433 TEST_MSSQL_USER=sa TEST_MSSQL_PASS=DBKonn-Test-1 TEST_MSSQL_DB=master
