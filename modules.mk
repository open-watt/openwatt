# =======================================================================
# OpenWatt -- module registry and resolver
#
# One line per module: key, requires, then the carriers it adapts to.
# A `?` marks a weak require, taken only once its own requires and one
# of its carriers are in the set. A module with carriers does nothing
# without one.
# An umbrella owns no code; a removed require drops the umbrella instead
# of failing. Each built key is passed to D as -version=<key>; code
# tests it with manager.features.has. What urt provides is a module in
# the standard set; a platform whose urt port lacks it removes it.
#
# Selection, from the command line:
#   MODULES   replaces the default set
#   WITH      added to the default set
#   WITHOUT   barred from the set, with an umbrella's members
# `make explain-modules` prints the resolved set and why each module is in.
# =======================================================================

module = $(eval MODULE_KEYS += $(strip $1))$(eval MOD_REQ_$(strip $1) := $(strip $2))$(eval MOD_CARRIERS_$(strip $1) := $(strip $3))
umbrella = $(call module,$1,$2)$(eval MOD_UMBRELLAS += $(strip $1))
owns = $(eval MOD_OWNS_$(strip $1) := $(strip $2))

$(call module, routerboot,    )
$(call module, shell,         )
$(call module, sync,          )
$(call module, profile,       )
$(call module, automation,    )
$(call module, fs,            )
$(call module, fs_host,       fs)
$(call module, fs_littlefs,   fs)
$(call module, fs_spiffs,     fs)
$(call module, fs_tuya_uf,    fs)
$(call module, aes_gcm,       )
$(call module, ecdsa,         )

$(call module, bridge,        )
$(call module, vlan,          )
$(call module, rdp,           udp)
$(call module, pcap_binary,   )
$(call module, pcap_cli,      )
$(call module, serial,        )
$(call module, wifi_radio,    )
$(call module, wifi_sta,      wifi_radio)
$(call module, wifi_ap,       wifi_radio)
$(call module, wpan,          )
$(call module, ethernet,      )
$(call module, i2c,           )
$(call module, spi,           )
$(call module, sfp,           i2c)
$(call module, pcf85063,      i2c)
$(call module, power_regulator, )

$(call module, ip_stack,      )
$(call module, inet,          ip_stack)
$(call module, inet6,         inet)
$(call module, udp,           , ethernet wifi_sta wifi_ap inet inet6)
$(call module, tcp,           ip_stack, inet inet6)
$(call module, ip_forward,    , inet inet6)
$(call module, ipv6_ra,       ip_forward inet6)
$(call module, dhcp_client,   ip_stack, inet inet6)
$(call module, dhcp_server,   ip_stack)
$(call module, dns_message,   )
$(call module, dns,           tcp inet dns_message)
$(call module, mdns,          udp inet6 dns_message)
$(call module, ntp,           udp inet)
$(call module, snmp,          udp inet)
$(call module, ppp,           inet)
$(call module, telnet,        tcp)
$(call module, tls,           tcp ecdsa)

$(call module, http_server,   tcp)
$(call module, http_client,   tcp)
$(call module, http_binding,  http_client profile)
$(call module, websocket,     http_server)
$(call module, http_files,    http_server fs)
$(call module, api,           http_server)
$(call module, ota,           http_server automation)
$(call module, mqtt,          tcp profile)
$(call module, mqtt_broker,   mqtt)
$(call module, esphome,       tcp profile)

$(call module, modbus_iface,  )
$(call module, modbus_node,   modbus_iface)
$(call module, modbus_binding, modbus_node profile)
$(call module, modbus_server, modbus_binding)
$(call module, modbus_snoop,  modbus_binding)
$(call module, modbus_request, modbus_node, shell telnet sync api)
$(call module, sunspec,       modbus_node profile)
$(call module, goodwe,        profile)
$(call module, can,           profile)
$(call module, obd,           can profile)
$(call module, ezsp,          )
$(call module, cpc,           )
$(call module, spinel,        )
$(call module, zigbee,        ezsp profile)
$(call module, ble,           profile)
$(call module, gpio,          )
$(call module, energy,        )
$(call module, tesla_twc,     )
$(call module, tesla_vehicle, ble aes_gcm ecdsa)

$(call umbrella, ip,          inet udp tcp)
$(call umbrella, ipv6,        inet6 udp tcp)
$(call umbrella, dhcp,        dhcp_client dhcp_server)
$(call umbrella, http,        http_server http_client)
$(call umbrella, gateway,     ip_forward dhcp_server ipv6_ra?)
$(call umbrella, l2,          bridge vlan)
$(call umbrella, wifi,        wifi_radio wifi_sta? wifi_ap?)
$(call umbrella, pcap,        pcap_binary pcap_cli)
$(call umbrella, modbus,      modbus_iface modbus_node modbus_binding modbus_server modbus_snoop modbus_request?)
$(call umbrella, full,        $(addsuffix ?,$(filter-out $(MOD_UMBRELLAS),$(MODULE_KEYS))))

# Files no naming convention places yet (src/-relative; a directory covers everything below it, the longest
# match wins). A file's module is its box; failing that, a basename that is a key or starts with <key>_ (or
# joins to one with its directories), then this table, then a directory named after a key. tools/modlint.d
# reports any row a convention already covers; each remaining row goes with a planned move or rename.

$(call owns, shell,         manager/console/live_view.d manager/console/graph.d manager/console/tree_view.d manager/console/bitmap.d)
$(call owns, serial,        router/stream/usb_serial.d)
$(call owns, pcap_binary,   router/pcap.d router/pcap_server.d)
$(call owns, sfp,           router/iface/sff8472.d)
$(call owns, udp,           router/iface/endpoint.d)
$(call owns, ip_stack,      protocol/ip/)
$(call owns, inet6,         protocol/ip/icmp6.d protocol/ip/mld.d protocol/ip/nd.d)
$(call owns, ipv6_ra,       protocol/ip/ra.d)
$(call owns, dhcp_client,   protocol/dhcp/)
$(call owns, dhcp_server,   protocol/dhcp/lease.d)
$(call owns, http_files,    protocol/http/fileserver.d)
$(call owns, mqtt_broker,   protocol/mqtt/session.d protocol/mqtt/topic.d)
$(call owns, modbus_iface,  protocol/modbus/)
$(call owns, tesla_twc,     protocol/tesla/)

# mod_resolve(roots, barred) closes over the mod_root sets named in roots into MOD_SET, MOD_WHY_<key> and MOD_ERRORS.

mod_root = $(eval MOD_REQ_@$1 := $3)$(eval MOD_LABEL_@$1 := $2)$(eval MOD_UMBRELLAS += @$1)
mod_hard = $(filter-out %?,$(MOD_REQ_$1))
mod_weak = $(patsubst %?,%,$(filter %?,$(MOD_REQ_$1)))
mod_ready = $(if $(filter-out $(MOD_SET),$(call mod_hard,$1)),,$(if $(MOD_CARRIERS_$1),$(filter $(MOD_CARRIERS_$1),$(MOD_SET)),y))
mod_add = $(if $(filter $1,$(MOD_SET)),,$(eval MOD_SET += $1)$(eval MOD_WHY_$1 := $2))
mod_chain = $1$(if $(filter @%,$(MOD_WHY_$1)), ($(MOD_LABEL_$(MOD_WHY_$1))), <- $(call mod_chain,$(MOD_WHY_$1)))
mod_barred_by = $(if $(filter $1,$(WITHOUT)),WITHOUT,$(if $(filter $1,$(BOARD_WITHOUT)),BOARD_WITHOUT,$(if $(filter $1,$(PLATFORM_WITHOUT)),PLATFORM_WITHOUT,WITHOUT)))
mod_refuse = $(if $(filter $1,$(MOD_UMBRELLAS)),$(eval MOD_DROPPED += $1),$(eval MOD_ERRORS += $(call mod_barred_by,$2)=$2:~required~by~$(subst $(mod_space),~,$(call mod_chain,$1))))
mod_visit_hard = $(foreach k,$(call mod_hard,$1),$(if $(filter $k,$(MOD_BARRED)),$(call mod_refuse,$1,$k),$(call mod_add,$k,$1)))
mod_visit_weak = $(foreach k,$(call mod_weak,$1),$(if $(filter $k,$(MOD_BARRED) $(MOD_SET)),,$(if $(call mod_ready,$k),$(call mod_add,$k,$1))))
mod_close = $(foreach m,$(filter-out $(MOD_VISITED),$(MOD_SET)),$(eval MOD_VISITED += $m)$(call mod_visit_hard,$m))$(foreach m,$(MOD_SET),$(call mod_visit_weak,$m))$(if $(filter-out $(MOD_VISITED),$(MOD_SET)),$(call mod_close))
mod_near = $(foreach k,$(MODULE_KEYS),$(if $(findstring $1,$k)$(findstring $k,$1),$k))
mod_unknown = $(foreach n,$(patsubst %?,%,$1),$(if $(filter $n,$(MODULE_KEYS)),,$(eval MOD_ERRORS += unknown~module~'$n'$(if $(call mod_near,$n),;~did~you~mean~$(subst $(mod_space),~or~,$(strip $(call mod_near,$n)))?))))
mod_space := $(subst ,, )

mod_members = $(foreach m,$1,$m $(if $(filter $m,$(MOD_UMBRELLAS)),$(call mod_members,$(subst ?,,$(MOD_REQ_$m)))))
mod_resolve = $(strip $(call mod_unknown,$(foreach r,$1,$(MOD_REQ_@$r)) $2)$(eval MOD_BARRED := $2)$(eval MOD_SET := $(addprefix @,$1))$(eval MOD_VISITED :=)$(call mod_close)$(eval MOD_SET := $(sort $(filter-out @% $(MOD_DROPPED),$(MOD_SET)))))
mod_report = $(if $(MOD_ERRORS),$(error module selection failed:$(mod_newline)$(subst ~, ,$(subst $(mod_space),$(mod_newline),$(strip $(MOD_ERRORS))))))

define mod_newline


endef
mod_uncarried = $(foreach m,$(MOD_SET),$(if $(MOD_CARRIERS_$m),$(if $(filter $(MOD_CARRIERS_$m),$(MOD_SET)),,$m)))
mod_explain = $(foreach l,$(MOD_EXPLAIN),$(info $(subst ~, ,$l)))
