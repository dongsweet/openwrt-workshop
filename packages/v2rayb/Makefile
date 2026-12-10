include $(TOPDIR)/rules.mk

PKG_NAME:=v2rayb
PKG_VERSION:=0.1.0
PKG_RELEASE:=195
PKG_MAINTAINER:=local
PKG_LICENSE:=MIT
PKGARCH:=all

include $(INCLUDE_DIR)/package.mk

define Build/Compile
	true
endef

define Package/v2rayb
  SECTION:=net
  CATEGORY:=Network
  TITLE:=v2rayB unified proxy control plane
  DEPENDS:=+sqlite3-cli +v2ray-core +xray-core +mosdns +nftables-json +bind-dig +curl +coreutils-base64 +ucode +ucode-mod-fs
endef

define Package/v2rayb/description
  Database-backed V2Ray lifecycle manager with dnsmasq as the primary resolver and a narrow MosDNS Google Play branch.
endef

define Package/v2rayb/conffiles
/etc/v2rayB/rules/direct_domains.txt
/etc/v2rayB/rules/direct_ipv4.txt
/etc/v2rayB/rules/direct_ipv6.txt
endef

define Package/v2rayb/install
	$(INSTALL_DIR) $(1)/etc/v2rayB/rules
	$(INSTALL_DATA) ./files/etc/v2rayB/schema.sql $(1)/etc/v2rayB/
	$(INSTALL_DATA) ./files/etc/v2rayB/rules/*.txt $(1)/etc/v2rayB/rules/
	rm -f $(1)/etc/v2rayB/rules/force_proxy_domains.txt
	$(INSTALL_DIR) $(1)/usr/share/v2rayB
	$(INSTALL_DATA) ./files/etc/v2rayB/rules/direct_ipv4.txt $(1)/usr/share/v2rayB/direct_ipv4.apnic.txt
	$(INSTALL_DIR) $(1)/usr/libexec/v2rayB
	$(INSTALL_BIN) ./files/usr/libexec/v2rayB/v2rayBctl $(1)/usr/libexec/v2rayB/
	$(INSTALL_BIN) ./files/usr/libexec/v2rayB/v2rayB-subscription $(1)/usr/libexec/v2rayB/
	$(INSTALL_BIN) ./files/usr/libexec/v2rayB/v2rayB-subscription-download $(1)/usr/libexec/v2rayB/
	$(INSTALL_BIN) ./files/usr/libexec/v2rayB/v2rayB-profile-json-read $(1)/usr/libexec/v2rayB/
	$(INSTALL_BIN) ./files/usr/libexec/v2rayB/v2rayB-data-status $(1)/usr/libexec/v2rayB/
	$(INSTALL_BIN) ./files/usr/libexec/v2rayB/v2rayB-cn-ip-update $(1)/usr/libexec/v2rayB/
	$(INSTALL_BIN) ./files/usr/libexec/v2rayB/v2rayB-apnic-convert $(1)/usr/libexec/v2rayB/
	$(INSTALL_BIN) ./files/usr/libexec/v2rayB/v2rayB-geodata-update $(1)/usr/libexec/v2rayB/
	$(INSTALL_DIR) $(1)/usr/share/v2rayB
	$(INSTALL_DATA) ./files/usr/share/v2rayB/geoip-cn.dat $(1)/usr/share/v2rayB/
	$(INSTALL_DATA) ./files/usr/share/v2rayB/geoip-cn.version $(1)/usr/share/v2rayB/
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) ./files/usr/bin/v2rayB-watchdog $(1)/usr/bin/
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/etc/init.d/v2rayB $(1)/etc/init.d/
endef

define Package/v2rayb/postinst
#!/bin/sh
[ -n "$$IPKG_INSTROOT" ] || {
	# Engine services stay inactive; v2rayB starts the selected binary itself.
	/etc/init.d/xray disable >/dev/null 2>&1 || true
	/etc/init.d/v2ray disable >/dev/null 2>&1 || true
	/usr/libexec/v2rayB/v2rayBctl init-db >/dev/null 2>&1 || exit 1
	/usr/libexec/v2rayB/v2rayB-cn-ip-update --install >/dev/null 2>&1 || true
	# Geo data is no longer shipped by an apk package. Seed the engine asset
	# directory from the bundled CN dataset so a fresh install works offline.
	mkdir -p /usr/share/v2ray /usr/share/xray /tmp/v2rayB
	bundled=/usr/share/v2rayB/geoip-cn.dat
	if [ -f "$$bundled" ]; then
		if [ ! -s /usr/share/v2ray/geoip.dat ] ||
		   [ "$$(wc -c < /usr/share/v2ray/geoip.dat)" -lt "$$(wc -c < "$$bundled")" ]; then
			cp "$$bundled" /usr/share/v2ray/geoip.dat
			chmod 644 /usr/share/v2ray/geoip.dat
		fi
		[ -s /usr/share/v2ray/geosite.dat ] || : > /usr/share/v2ray/geosite.dat
		[ -s /tmp/v2rayB/geodata-version ] ||
			cp /usr/share/v2rayB/geoip-cn.version /tmp/v2rayB/geodata-version 2>/dev/null || true
	fi
	[ -e /usr/share/xray/geoip.dat ] || ln -sf ../v2ray/geoip.dat /usr/share/xray/geoip.dat
	[ -e /usr/share/xray/geosite.dat ] || ln -sf ../v2ray/geosite.dat /usr/share/xray/geosite.dat
	service_enabled="$$(/usr/libexec/v2rayB/v2rayBctl status 2>/dev/null | sed -n 's/^service_enabled=//p' | head -n1)"
	if [ "$$service_enabled" = 1 ]; then
		/etc/init.d/v2rayB enable >/dev/null 2>&1 || exit 1
		before_state="$$(/usr/libexec/v2rayB/v2rayBctl status 2>/dev/null | sed -n 's/^state=//p' | head -n1)"
		case "$$before_state" in
			proxy|probing) /etc/init.d/v2rayB restart >/dev/null 2>&1 || exit 1 ;;
			suspended) ;;
			*) /etc/init.d/v2rayB start >/dev/null 2>&1 ;;
		esac
		start_status=$$?
		state="$$(/usr/libexec/v2rayB/v2rayBctl status 2>/dev/null | sed -n 's/^state=//p' | head -n1)"
		if [ "$$start_status" != 0 ] && [ "$$state" != suspended ] && [ "$$state" != probing ]; then
			exit 1
		fi
		if [ "$$state" = suspended ] || [ "$$state" = probing ]; then
			logger -t v2rayB "upgrade completed; proxy unavailable, traffic and DNS imports suspended"
		fi
	else
		/etc/init.d/v2rayB disable >/dev/null 2>&1 || true
	fi
}
exit 0
endef

define Package/v2rayb/prerm
#!/bin/sh
[ -n "$$IPKG_INSTROOT" ] || /etc/init.d/v2rayB stop >/dev/null 2>&1 || exit 1
exit 0
endef

define Package/luci-app-v2rayb
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=Applications
  TITLE:=LuCI support for v2rayB
  DEPENDS:=+v2rayb +luci-base +rpcd-mod-ucode
endef

define Package/luci-app-v2rayb/description
  JavaScript LuCI control and node/profile configuration for v2rayB.
endef

define Package/luci-app-v2rayb/install
	$(INSTALL_DIR) $(1)/www/luci-static/resources/view/v2rayB
	$(INSTALL_DATA) ./files/www/luci-static/resources/view/v2rayB/overview.js $(1)/www/luci-static/resources/view/v2rayB/
	$(INSTALL_DIR) $(1)/usr/share/luci/menu.d
	$(INSTALL_DATA) ./files/usr/share/luci/menu.d/luci-app-v2rayb.json $(1)/usr/share/luci/menu.d/
	$(INSTALL_DIR) $(1)/usr/share/rpcd/ucode
	$(INSTALL_BIN) ./files/usr/share/rpcd/ucode/luci.v2rayb $(1)/usr/share/rpcd/ucode/
	$(INSTALL_DIR) $(1)/usr/share/rpcd/acl.d
	$(INSTALL_DATA) ./files/usr/share/rpcd/acl.d/luci-app-v2rayb.json $(1)/usr/share/rpcd/acl.d/
endef

define Package/luci-app-v2rayb/postinst
#!/bin/sh
[ -n "$$IPKG_INSTROOT" ] || /etc/init.d/rpcd restart >/dev/null 2>&1
exit 0
endef

$(eval $(call BuildPackage,v2rayb))
$(eval $(call BuildPackage,luci-app-v2rayb))
