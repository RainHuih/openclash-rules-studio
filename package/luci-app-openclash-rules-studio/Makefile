include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-openclash-rules-studio
PKG_VERSION:=0.1.1
PKG_RELEASE:=23
PKG_LICENSE:=MIT
PKG_MAINTAINER:=Hugh

include $(INCLUDE_DIR)/package.mk

define Package/$(PKG_NAME)
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=OpenClash Rules Studio
  DESCRIPTION:=Manage OpenClash rules, providers, and Fake-IP exclusions safely.
  DEPENDS:=+luci-base +luci-compat +luci-lib-jsonc +luci-lib-nixio +ruby +ruby-digest +curl +luci-app-openclash
  PKGARCH:=all
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
endef

define Build/Compile
endef

define Package/$(PKG_NAME)/install
	$(CP) ./root/. $(1)/
	$(INSTALL_DIR) $(1)/etc/openclash/rules-studio
	$(INSTALL_CONF) ./root/etc/openclash/rules-studio/settings.json $(1)/etc/openclash/rules-studio/settings.json
endef

define Package/$(PKG_NAME)/conffiles
/etc/openclash/rules-studio/settings.json
endef

$(eval $(call BuildPackage,$(PKG_NAME)))
