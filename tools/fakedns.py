#!/usr/bin/env python3
"""Создать локальную копию клиентского Xray JSON для проверки одного имени."""
import argparse
import ipaddress
import json
import os
from pathlib import Path
import re
import sys


class InvalidProfile(ValueError):
    """Сообщение не включает значения из файла."""


def require(condition, message):
    if not condition:
        raise InvalidProfile(message)


def unique_object(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), "Повторяющийся ключ в JSON.")
    return obj


def check_domain(domain):
    labels = domain.lower().split(".")
    require(domain.isascii() and len(domain) <= 253 and len(labels) >= 2 and not labels[-1].isdigit()
            and all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
                    for label in labels),
            "Нужно одно полное имя ASCII или Punycode без схемы, порта, точки в конце и масок.")
    return domain.lower()


def validate_route(profile, tag):
    routing = profile.get("routing")
    require(isinstance(routing, dict) and routing.get("domainStrategy", "AsIs") == "AsIs",
            "Для этого примера нужен routing с domainStrategy AsIs.")
    rules = routing.get("rules")
    require(isinstance(rules, list) and rules and isinstance(rules[0], dict),
            "Нужно существующее первое правило для DNS.")
    rule = rules[0]
    require(set(rule) <= {"type", "inboundTag", "network", "port", "outboundTag"}
            and rule.get("type", "field") == "field" and rule.get("inboundTag") == [tag]
            and rule.get("port") in (53, "53")
            and rule.get("network", "tcp,udp") in ("udp,tcp", "tcp,udp"),
            "Первое правило должно отправлять TCP и UDP порта 53 выбранного входа в DNS.")
    outbounds = profile.get("outbounds")
    require(isinstance(outbounds, list) and outbounds
            and all(isinstance(item, dict) for item in outbounds),
            "Нужны клиентские outbounds.")
    target = rule.get("outboundTag")
    matches = [item for item in outbounds if item.get("tag") == target]
    require(target and len(matches) == 1 and matches[0].get("protocol") == "dns"
            and matches[0].get("settings", {}) == {},
            "Нужен существующий DNS-выход без особых правил обработки запросов.")
    for item in outbounds:
        stream = item.get("streamSettings", {})
        require(isinstance(stream, dict) and isinstance(stream.get("sockopt", {}), dict)
                and stream.get("sockopt", {}).get("domainStrategy", "AsIs") == "AsIs"
                and item.get("targetStrategy", "AsIs") == "AsIs",
                "Проверьте принудительное разрешение имён в outbounds.")


def find_input(profile, tag):
    inbounds = profile.get("inbounds")
    require(isinstance(inbounds, list) and inbounds, "Нужны клиентские inbounds.")
    for item in inbounds:
        require(isinstance(item, dict) and (
            item.get("protocol") == "tun" or (
                item.get("protocol") in ("http", "socks")
                and item.get("listen") in ("127.0.0.1", "::1"))),
            "Допустимы только клиентские TUN и локальные HTTP/SOCKS. Проверьте тип файла.")
    matches = [item for item in inbounds if item.get("tag") == tag]
    require(tag and len(matches) == 1, "Нужен уникальный tag клиентского входа.")
    item = matches[0]
    settings = item.get("settings", {})
    require(item["protocol"] == "tun" or (
        item["protocol"] == "socks" and isinstance(settings, dict) and settings.get("udp") is True),
        "Выберите TUN или локальный SOCKS с UDP.")
    return item


def prepare(profile, tag, domain):
    domain = check_domain(domain)
    require(isinstance(profile, dict) and not any(
        key.lower() in ("fakedns", "fakednsenabled", "remotednsip", "domesticdnsip")
        for key in profile),
        "Нужен полный клиентский Xray JSON без FakeDNS. Для Happ используйте настройку приложения.")
    inbound = find_input(profile, tag)
    validate_route(profile, tag)

    dns = profile.get("dns")
    require(isinstance(dns, dict) and not dns.get("script") and not dns.get("enableParallelQuery"),
            "Требуется обычный раздел dns без сценариев и параллельных запросов.")
    servers = dns.get("servers")
    require(isinstance(servers, list) and servers, "Сначала настройте рабочий DNS клиента.")
    for server in servers:
        require(isinstance(server, str), "Нужны простые DNS-серверы с IP-адресами.")
        try:
            ipaddress.ip_address(server)
        except ValueError:
            raise InvalidProfile("Для автоматической проверки нужны DNS-серверы в виде IP.") from None
    require(domain not in json.dumps(profile, ensure_ascii=False).lower(),
            "Имя уже встречается в профиле. Выберите отдельный тестовый домен.")
    strategy = dns.get("queryStrategy", "UseIP")
    require(strategy in ("UseIP", "UseIPv4"), "Поддерживаются только UseIP и UseIPv4.")
    ipv4 = {"ipPool": "198.18.0.0/15", "poolSize": 4096}
    ipv6 = {"ipPool": "2001:2::/48", "poolSize": 4096}
    pools = [ipv4, ipv6] if strategy == "UseIP" else [ipv4]
    for pool in pools:
        network = ipaddress.ip_network(pool["ipPool"])
        require(all(ipaddress.ip_address(server) not in network for server in servers),
                "Адрес резолвера пересекается с пулом FakeDNS.")

    sniff = inbound.get("sniffing", {})
    require(isinstance(sniff, dict) and not sniff.get("routeOnly")
            and not sniff.get("domainsExcluded") and not sniff.get("ipsExcluded")
            and sniff.get("enabled", True) is True,
            "Конфликт существующих настроек sniffing. Проверьте их вручную.")
    overrides = sniff.get("destOverride", [])
    require(isinstance(overrides, list) and all(x in ("http", "tls", "quic") for x in overrides)
            and not (overrides and sniff.get("metadataOnly")),
            "Проверьте существующие значения destOverride и metadataOnly.")

    profile["fakedns"] = pools if len(pools) > 1 else pools[0]
    servers.append({"address": "fakedns", "domains": ["full:" + domain],
                    "skipFallback": True, "finalQuery": True})
    inbound["sniffing"] = dict(sniff, enabled=True, destOverride=overrides + ["fakedns"],
                               metadataOnly=sniff.get("metadataOnly", not overrides), routeOnly=False)
    return profile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="Полный клиентский JSON")
    parser.add_argument("output", type=Path, help="Новый файл в личном каталоге")
    parser.add_argument("--inbound", required=True, help="Точный tag входа TUN или SOCKS")
    parser.add_argument("--domain", required=True, help="Одно имя для проверки")
    args = parser.parse_args()
    try:
        profile = json.loads(args.source.read_text(encoding="utf-8-sig"), object_pairs_hook=unique_object)
        result = prepare(profile, args.inbound, args.domain)
        content = (json.dumps(result, indent=2, ensure_ascii=False, allow_nan=False) + "\n").encode()
        with open(args.output, "xb",
                  opener=lambda path, flags: os.open(path, flags, 0o600)) as output:
            output.write(content)
    except InvalidProfile as error:
        print(error, file=sys.stderr)
    except FileExistsError:
        print("Выберите новый файл. Перезапись запрещена.", file=sys.stderr)
    except (ValueError, RecursionError):
        print("Ошибка JSON. Нужен один объект UTF-8 без комментариев.", file=sys.stderr)
    except OSError:
        print("Не удалось прочитать профиль или записать копию. Проверьте пути и права.", file=sys.stderr)
    else:
        print("Копия создана. Проверьте её с помощью xray run -test до импорта.")
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
