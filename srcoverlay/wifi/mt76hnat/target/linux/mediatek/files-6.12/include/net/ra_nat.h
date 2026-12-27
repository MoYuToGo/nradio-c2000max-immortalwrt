/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * Compatibility header for the MediaTek HNAT skb tag.
 *
 * The vendor kernel carries a private <net/ra_nat.h> with the FOE_INFO_LEN
 * definition used by 999-hnat-12 (pskb_expand_head preserves the tag).  The
 * mainline kernel has no such header, so provide only the size the patch
 * needs.
 */
#ifndef _NET_RA_NAT_H
#define _NET_RA_NAT_H

#define FOE_INFO_LEN	(10 + 6)

#endif /* _NET_RA_NAT_H */
