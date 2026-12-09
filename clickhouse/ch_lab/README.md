## Поднять стенд

`docker compose up -d`
`curl http://localhost:8123/ping`

## Подключиться

`docker exec -it ch-lab clickhouse-client --password chlab`

## Остановить

`docker compose down -v`
`docker compose restart`