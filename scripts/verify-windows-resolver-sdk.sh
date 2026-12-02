#!/bin/sh
# Compile against the installed x64 Windows SDK. On a cross host, callers
# may supply its include roots and case-insensitive VFS overlay as arguments.
set -eu
compiler=$1
shift
"$compiler" --target=x86_64-pc-windows-msvc -x c -std=c11 -fsyntax-only "$@" - <<'ORACLE'
#define _WIN32_WINNT 0x0601
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include <stddef.h>
#define OFFSET(T, F, N) _Static_assert(offsetof(T, F) == N, #T "." #F)
#define LAYOUT(T, S, A) _Static_assert(sizeof(T) == S && _Alignof(T) == A, #T)
LAYOUT(IP_ADAPTER_ADDRESSES_LH, 448, 8);
OFFSET(IP_ADAPTER_ADDRESSES_LH, Length, 0);
OFFSET(IP_ADAPTER_ADDRESSES_LH, Next, 8);
OFFSET(IP_ADAPTER_ADDRESSES_LH, FirstUnicastAddress, 24);
OFFSET(IP_ADAPTER_ADDRESSES_LH, FirstDnsServerAddress, 48);
OFFSET(IP_ADAPTER_ADDRESSES_LH, DnsSuffix, 56);
OFFSET(IP_ADAPTER_ADDRESSES_LH, OperStatus, 104);
OFFSET(IP_ADAPTER_ADDRESSES_LH, FirstDnsSuffix, 440);
LAYOUT(IP_ADAPTER_UNICAST_ADDRESS_LH, 64, 8);
OFFSET(IP_ADAPTER_UNICAST_ADDRESS_LH, Length, 0);
OFFSET(IP_ADAPTER_UNICAST_ADDRESS_LH, Next, 8);
OFFSET(IP_ADAPTER_UNICAST_ADDRESS_LH, Address, 16);
OFFSET(IP_ADAPTER_UNICAST_ADDRESS_LH, DadState, 40);
OFFSET(IP_ADAPTER_UNICAST_ADDRESS_LH, OnLinkPrefixLength, 56);
LAYOUT(IP_ADAPTER_DNS_SERVER_ADDRESS_XP, 32, 8);
OFFSET(IP_ADAPTER_DNS_SERVER_ADDRESS_XP, Length, 0);
OFFSET(IP_ADAPTER_DNS_SERVER_ADDRESS_XP, Next, 8);
OFFSET(IP_ADAPTER_DNS_SERVER_ADDRESS_XP, Address, 16);
LAYOUT(SOCKET_ADDRESS, 16, 8);
OFFSET(SOCKET_ADDRESS, lpSockaddr, 0);
OFFSET(SOCKET_ADDRESS, iSockaddrLength, 8);
LAYOUT(IP_ADAPTER_DNS_SUFFIX, 520, 8);
OFFSET(IP_ADAPTER_DNS_SUFFIX, Next, 0);
OFFSET(IP_ADAPTER_DNS_SUFFIX, String, 8);
LAYOUT(SOCKADDR_IN, 16, 4);
OFFSET(SOCKADDR_IN, sin_family, 0);
OFFSET(SOCKADDR_IN, sin_port, 2);
OFFSET(SOCKADDR_IN, sin_addr, 4);
LAYOUT(SOCKADDR_IN6, 28, 4);
OFFSET(SOCKADDR_IN6, sin6_family, 0);
OFFSET(SOCKADDR_IN6, sin6_port, 2);
OFFSET(SOCKADDR_IN6, sin6_flowinfo, 4);
OFFSET(SOCKADDR_IN6, sin6_addr, 8);
OFFSET(SOCKADDR_IN6, sin6_scope_id, 24);
_Static_assert(AF_UNSPEC == 0 && AF_INET == 2 && AF_INET6 == 23, "family");
_Static_assert((GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST |
                GAA_FLAG_SKIP_FRIENDLY_NAME) == 0x26, "flags");
_Static_assert(IfOperStatusUp == 1 && IpDadStateDeprecated == 3 &&
               IpDadStatePreferred == 4, "eligibility");
_Static_assert(sizeof(ULONG) == 4 && sizeof(WCHAR) == 2, "scalars");
typedef ULONG (WINAPI *Query)(ULONG, ULONG, PVOID, PIP_ADAPTER_ADDRESSES, PULONG);
_Static_assert(_Generic(&GetAdaptersAddresses, Query: 1, default: 0), "entry");
ORACLE
