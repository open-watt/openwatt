# =======================================================================
# OpenWatt -- module registry and resolver
#
# One line per module: key, requires, then the carriers it adapts to.
# A plain require is brought along: selecting the module pulls it in.
# `x!` is a deal-breaker: x must come from elsewhere (the lists, WITH, or
# another module's bring-along) and is never pulled in; without it the
# module cannot come, and selecting it by name is an error. `x?` is
# optional: x comes, with its bring-alongs, if none of them is excluded
# by WITHOUT and none lacks a deal-breaker, and is skipped otherwise. A
# module with carriers does nothing without one in the set. A group such
# as wifi or full is a module with no files of its own, and lists only
# what it means to contain.
# Each built key is passed to D as -version=<key>; code tests it with
# manager.features.has.
#
# The set merges PLATFORM_MODULES, the drivers platform.mk names and a
# board.mk edits (an entry whose deal-breaker is missing is skipped), with
# APP_MODULES, the application (`full` unless the platform or the board
# names another). From the command line:
#   MODULES   replaces the application list
#   WITH      added to the set
#   WITHOUT   barred from the set
# `make explain-modules` prints the resolved set and why each module is in.
# =======================================================================

module = $(eval MODULE_KEYS += $(strip $1))$(eval MOD_REQ_$(strip $1) := $(strip $2))$(eval MOD_CARRIERS_$(strip $1) := $(strip $3))
owns = $(eval MOD_OWNS_$(strip $1) := $(strip $2))

$(call module, shell,         )
$(call module, sync,          )
$(call module, profile,       )
$(call module, automation,    )
$(call module, fs,            )
$(call module, hostfs,        fs)
$(call module, littlefs,      fs)
$(call module, spiffs,        fs)
$(call module, tuya_uf,       fs)
$(call module, aes_gcm,       )
$(call module, ecdsa,         )

$(call module, bridge,        )
$(call module, vlan,          )
$(call module, rdp,           udp)
$(call module, pcap,          )
$(call module, serial,      )
$(call module, wifi_radio,  )
$(call module, wifi_sta,    wifi_radio!)
$(call module, wifi_ap,     wifi_radio!)
$(call module, wpan,        )
$(call module, ethernet,    )
$(call module, i2c,         )
$(call module, spi,         )
$(call module, sfp,         i2c!)
$(call module, smartevse,   spi!)
$(call module, pcf85063,      i2c!)
$(call module, power_regulator, )

$(call module, ip_stack,      )
$(call module, inet,          ip_stack)
$(call module, inet6,         inet)
$(call module, udp,           , ethernet wifi_sta wifi_ap inet inet6)
$(call module, tcp,           ip_stack, inet inet6)
$(call module, ip_forward,    , inet inet6)
$(call module, ipv6_ra,       ip_forward inet6!)
$(call module, dhcp_client,   ip_stack, inet inet6)
$(call module, dhcp_server,   ip_stack)
$(call module, dns,           tcp inet)
$(call module, ntp,           udp inet)
$(call module, snmp,          udp inet)
$(call module, ppp,           inet)
$(call module, telnet,        tcp)
$(call module, tls,           tcp ecdsa)

$(call module, http_server,   tcp)
$(call module, http_client,   tcp)
$(call module, http_binding,  http_client profile)
$(call module, websocket,     http_server)
$(call module, http_files,    http_server fs!)
$(call module, api,           http_server)
$(call module, ota,           http_server automation)
$(call module, mqtt,          tcp profile)
$(call module, mqtt_broker,   mqtt)
$(call module, esphome,       tcp profile)

$(call module, modbus,        profile)
$(call module, sunspec,       modbus)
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
$(call module, tesla_vehicle, ble! aes_gcm ecdsa)

$(call module, ip,            inet udp tcp)
$(call module, ipv6,          inet6 udp tcp)
$(call module, dhcp,          dhcp_client dhcp_server)
$(call module, http,          http_server http_client)
$(call module, gateway,       ip_forward dhcp_server ipv6_ra?)
$(call module, l2,            bridge vlan)
$(call module, node,          l2 pcap sync rdp)
$(call module, web,           http_server websocket api ota)
$(call module, wifi,          wifi_radio wifi_sta wifi_ap)
$(call module, endpoint,      shell? sync? automation? bridge? vlan? rdp? pcap? inet? inet6? dhcp_client? dns? ntp? snmp? ppp? telnet? tls? http_server? http_binding? websocket? http_files? api? ota? mqtt? mqtt_broker? esphome? modbus? sunspec? goodwe? can? obd? cpc? spinel? zigbee? energy? tesla_twc? tesla_vehicle?)
$(call module, crypto,        aes_gcm? ecdsa?)
$(call module, switch,        node ip dhcp_client)
$(call module, router,        switch ipv6 gateway)
$(call module, full,          endpoint gateway crypto)

# Files no naming convention places yet (src/-relative; a directory covers everything below it, the longest
# match wins). A file's module is its box; failing that, a basename that is a key or starts with <key>_ (or
# joins to one with its directories), then this table, then a directory named after a key. tools/modlint.d
# reports any row a convention already covers; each remaining row goes with a planned move or rename.

$(call owns, shell,         manager/console/live_view.d manager/console/graph.d manager/console/tree_view.d manager/console/bitmap.d)
$(call owns, serial,        router/stream/usb_serial.d)
$(call owns, sfp,           router/iface/sff8472.d)
$(call owns, udp,           router/iface/endpoint.d)
$(call owns, ip_stack,      protocol/ip/)
$(call owns, inet6,         protocol/ip/icmp6.d protocol/ip/mld.d protocol/ip/nd.d)
$(call owns, ipv6_ra,       protocol/ip/ra.d)
$(call owns, dhcp_client,   protocol/dhcp/)
$(call owns, dhcp_server,   protocol/dhcp/lease.d)
$(call owns, http_files,    protocol/http/fileserver.d)
$(call owns, mqtt_broker,   protocol/mqtt/session.d protocol/mqtt/topic.d)
$(call owns, tesla_twc,     protocol/tesla/)

# mod_resolve(roots, barred) closes over the mod_root sets named in roots into MOD_SET, MOD_WHY_<key> and MOD_ERRORS.

mod_root = $(eval MOD_REQ_@$1 := $3)$(eval MOD_LABEL_@$1 := $2)
mod_hard = $(filter-out %? %!,$(MOD_REQ_$1))
mod_need = $(patsubst %!,%,$(filter %!,$(MOD_REQ_$1)))
mod_weak = $(patsubst %?,%,$(filter %?,$(MOD_REQ_$1)))
mod_can = $(call mod_can_with,$(call mod_closure,$1))
mod_can_with = $(if $(filter $(MOD_BARRED),$1),,$(if $(filter-out $(MOD_SET) $1,$(foreach c,$1,$(call mod_need,$c))),,y))
mod_add = $(if $(filter $1,$(MOD_SET)),,$(eval MOD_SET += $1)$(eval MOD_WHY_$1 := $2))
mod_chain = $1$(if $(filter @%,$(MOD_WHY_$1)), ($(MOD_LABEL_$(MOD_WHY_$1))), <- $(call mod_chain,$(MOD_WHY_$1)))
mod_refuse = $(eval MOD_ERRORS += WITHOUT=$2:~$(call mod_cause,$1))
mod_cause = $(if $(filter @%,$1),named~by~$(subst $(mod_space),~,$(MOD_LABEL_$1)),required~by~$(subst $(mod_space),~,$(call mod_chain,$1)))
mod_visit_hard = $(foreach k,$(call mod_hard,$1),$(if $(filter $k,$(MOD_BARRED)),$(call mod_refuse,$1,$k),$(call mod_add,$k,$1)))
mod_visit_weak = $(foreach k,$(call mod_weak,$1),$(if $(filter $k,$(MOD_BARRED) $(MOD_SET)),,$(if $(call mod_can,$k),$(call mod_add,$k,$1))))
mod_check_needs = $(foreach m,$(filter-out @%,$(MOD_SET)),$(foreach n,$(call mod_need,$m),$(if $(filter $n,$(MOD_SET)),,$(eval MOD_ERRORS += $n~is~not~in~the~set:~$(subst $(mod_space),~,needed by $(call mod_chain,$m))))))
mod_close = $(foreach m,$(filter-out $(MOD_VISITED),$(MOD_SET)),$(eval MOD_VISITED += $m)$(call mod_visit_hard,$m))$(foreach m,$(MOD_SET),$(call mod_visit_weak,$m))$(if $(filter-out $(MOD_VISITED),$(MOD_SET)),$(call mod_close))
mod_near = $(foreach k,$(MODULE_KEYS),$(if $(findstring $1,$k)$(findstring $k,$1),$k))
mod_unknown = $(foreach n,$(patsubst %?,%,$(patsubst %!,%,$1)),$(if $(filter $n,$(MODULE_KEYS)),,$(eval MOD_ERRORS += unknown~module~'$n'$(if $(call mod_near,$n),;~did~you~mean~$(subst $(mod_space),~or~,$(strip $(call mod_near,$n)))?))))
mod_space := $(subst ,, )

mod_closure = $(if $(filter-out $1,$(foreach k,$1,$(call mod_hard,$k))),$(call mod_closure,$(sort $1 $(foreach k,$1,$(call mod_hard,$k)))),$1)
mod_prune = $(foreach e,$(filter-out $3,$1),$(if $(filter $2,$(call mod_closure,$e)),$(if $(filter $e,$2),,$(call mod_prune,$(call mod_hard,$e),$2,$3 $e) $(addsuffix ?,$(call mod_weak,$e))),$e))
mod_resolve = $(strip $(call mod_unknown,$(foreach r,$1,$(MOD_REQ_@$r)) $2)$(eval MOD_BARRED := $2)$(eval MOD_SET := $(addprefix @,$1))$(eval MOD_VISITED :=)$(call mod_close)$(call mod_check_needs)$(eval MOD_SET := $(sort $(filter-out @%,$(MOD_SET)))))
mod_report = $(if $(MOD_ERRORS),$(error module selection failed:$(mod_newline)$(subst ~, ,$(subst $(mod_space),$(mod_newline),$(strip $(MOD_ERRORS))))))

define mod_newline


endef
mod_uncarried = $(foreach m,$(MOD_SET),$(if $(MOD_CARRIERS_$m),$(if $(filter $(MOD_CARRIERS_$m),$(MOD_SET)),,$m)))
mod_explain = $(foreach l,$(MOD_EXPLAIN),$(info $(subst ~, ,$l)))
