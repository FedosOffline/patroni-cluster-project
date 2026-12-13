# Patroni + etcd + HAProxy + pull-backup (Ansible)

Кластер PostgreSQL 18 из трёх узлов под управлением Patroni (DCS - etcd),
балансировщик HAProxy и отдельная ВМ для pull-бэкапа. Развёртывание - Ansible.

## Схема

```text
                                                         ┌─────────────────────────┐
                         ┌─────────────────────────┐     │ backup .14: pull-бэкап  │
   клиент / psql  ─────► │ lb .10: HAProxy         │     │ pg-backup.timer 03:00   │
                         │ :5000 → лидер   (запись)│     │ pg_basebackup -X stream │
                         │ :5001 → реплики (чтение)│◄────│ -h lb -p 5001 -Ft -z    │
                         └─────────┬───────────────┘     └─────────────────────────┘
          HAProxy спрашивает       │ проксирует TCP на :5432
          у Patroni REST :8008     │ выбранного узла
          «ты лидер?»              ▼
     ┌──────────────────┬──────────────────┬──────────────────┐
     │ pg1              │ pg2              │ pg3              │
     │ Patroni :8008    │ Patroni :8008    │ Patroni :8008    │
     │ PostgreSQL :5432 │ PostgreSQL :5432 │ PostgreSQL :5432 │
     │ etcd :2379/:2380 │ etcd :2379/:2380 │ etcd :2379/:2380 │
     │ (лидер/реплика)  │  (реплика/лидер) │ (реплика/лидер)  │
     └────────┬─────────┴────────▲─────────┴────────▲─────────┘
              │  потоковая репликация (WAL)         │
              └─────────────────►┴──────────────────┘
            
     Patroni ⇄ etcd: «кто лидер?», «я жив» (ключи с TTL)
     etcd ⇄ etcd: Raft-кворум между собой (:2380)
```

## Узлы
| Имя    | IP             | Роль                         |
|--------|----------------|------------------------------|
| lb     | 192.168.122.10 | HAProxy (5000, 5001, 7000)   |
| pg1    | 192.168.122.11 | etcd + Patroni + PostgreSQL  |
| pg2    | 192.168.122.12 | etcd + Patroni + PostgreSQL  |
| pg3    | 192.168.122.13 | etcd + Patroni + PostgreSQL  |
| backup | 192.168.122.14 | pull-backup                  |

Версии: Ubuntu 26.04 LTS, PostgreSQL 18, Patroni 4.1, etcd 3.5, HAProxy 3.2.
Лидер выбирается автоматически и не обязан быть pg1.

## Требования к стенду
- 5 ВМ с Ubuntu LTS, hostname = имя из inventory.ini
- пользователь с SSH-ключом и sudo без пароля (ansible_user в inventory.ini)
- путь к ключу в ansible.cfg
- на другом стенде: `ansible_host` пяти узлов в `inventory.ini` и `pg_subnet` в `group_vars/all.yml`;
  имена хостов (pg1-3, lb, backup) и групп не менять — на них ссылаются плейбуки
- `ansible_user` и путь к ключу (`ansible.cfg`); у пользователя sudo без пароля
  (или запускать `ansible-playbook site.yml -K`)
## Запуск
    cd ~/patroni-project
    ansible-playbook site.yml
Плейбуки идемпотентны: повторный запуск даёт changed=0.
Порядок: base -> etcd -> postgres_patroni -> patroni -> haproxy -> seed -> backup -> backup_job.

## Проверка
    ansible pg1 -a "sudo -u postgres patronictl -c /etc/patroni/config.yml list"
    psql -h 192.168.122.10 -p 5000 -U postgres -c "select pg_is_in_recovery()"   # f
    psql -h 192.168.122.10 -p 5001 -U postgres -c "select pg_is_in_recovery()"   # t
    HAProxy stats: http://192.168.122.10:7000

## Данные
База appdb (~1.1 ГБ): customers 200 000, events 4 500 000 строк. Создаётся seed.yml один раз.

## Failover
- мягкий: systemctl stop patroni на лидере -> новый лидер за ~5–8 с
- жёсткий: virsh destroy <vm> -> ~30 с (TTL лидера)
- старый лидер возвращается репликой (pg_rewind)

## Бэкап
- pg_basebackup с реплики через lb:5001, пользователь replicator, .pgpass
- systemd timer: ежедневно 03:00 UTC, хранится 3 копии в /var/backups/pg
- ручной запуск: sudo systemctl start pg-backup.service; журнал: journalctl -u pg-backup

## Восстановление (проверка копии)

Копия разворачивается на ВМ `backup` во временном PostgreSQL на порту 5433,
боевой кластер не затрагивается. Под пользователем pgbackup (`sudo -iu pgbackup`):

```bash
export PATH=/usr/lib/postgresql/18/bin:$PATH
LAST=$(ls -1dt /var/backups/pg/base-* | head -1); echo "Берём: $LAST"
R=/var/lib/pgbackup/restore-test
rm -rf $R; mkdir -m 700 $R                    # 700 обязательно

tar -xzf $LAST/base.tar.gz -C $R
mkdir -p $R/pg_wal
tar -xzf $LAST/pg_wal.tar.gz -C $R/pg_wal
rm -f $R/standby.signal $R/recovery.signal    # копия снята с реплики

pg_ctl -D $R -l $R/restore.log \
  -o "-p 5433 -c listen_addresses=127.0.0.1 -c unix_socket_directories=/tmp -c hba_file=$R/pg_hba.conf -c ident_file=$R/pg_ident.conf" \
  start
```

Проверка (ожидаем `f|4500000|200000|1131 MB` и одинаковые md5):

```bash
export PGPASSWORD=project-postgres-pw
psql -h 127.0.0.1 -p 5433 -U postgres -d appdb -Atc "select pg_is_in_recovery(), (select count(*) from events), (select count(*) from customers), pg_size_pretty(pg_database_size('appdb'));"
psql -h 127.0.0.1 -p 5433 -U postgres -d appdb -Atc "select md5(string_agg(payload, '' order by id)) from events where id <= 1000;"
psql -h 192.168.122.10 -p 5001 -U postgres -d appdb -Atc "select md5(string_agg(payload, '' order by id)) from events where id <= 1000;"
```

Уборка: `pg_ctl -D $R stop; rm -rf $R`.

Типичные ошибки: `Permission denied` на lock-файле — забыт `unix_socket_directories=/tmp`;
`could not load pg_hba.conf` — забыты `hba_file`/`ident_file`;
`invalid permissions` — каталог создан не с `-m 700`.
## Грабли, которые встретились
- pg_hba: host all не покрывает replication, нужно отдельное правило (и для 127.0.0.1)
- файл конфига сам не применяется: reload Patroni (handler)
- после отката снимка ВМ часы отстают -> apt «Release file is not valid yet».
Решение: ansible 'all:!backup' -a "date -u -s @$(date +%s)"
- HAProxy сразу после старта считает серверы живыми -> init-state down
- unattended-upgrades держит блокировку dpkg -> lock_timeout у apt
- Patroni требует python3-etcd даже при секции etcd3

## Что бы изменил в проде
Балансировщик в стенде один (lb), и это единая точка отказа: если он упал, клиенты
теряют доступ к кластеру, а pull-бэкап не снимется, потому что идёт через lb:5001.
В проде поставил бы два HAProxy и VIP на keepalived.

Также: TLS (etcd, Patroni, PostgreSQL), пароли в ansible-vault, NTP/chrony,
архивация WAL (PITR), мониторинг и алерты, отдельный диск под бэкапы,
pg_hba уже, чем вся подсеть, firewall, шифрование бэкапов.
