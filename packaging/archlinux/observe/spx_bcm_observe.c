// SPDX-License-Identifier: GPL-2.0-only
/* One snapshot of the Surface Pro X APPS resource voter on module load. */
#include <linux/device.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/of_platform.h>
#include <linux/platform_device.h>
#include <soc/qcom/cmd-db.h>
#include <soc/qcom/rpmh.h>
#include <soc/qcom/tcs.h>

static int __init spx_bcm_observe_init(void)
{
	static const char * const ids[] = { "MC0", "ACV", "ALC" };
	struct tcs_cmd cmds[ARRAY_SIZE(ids)] = {};
	struct platform_device *pdev;
	struct device_node *np;
	struct device *dev;
	int ret = -ENODEV;
	size_t i;

	if (!of_machine_is_compatible("microsoft,surface-pro-x") ||
	    !of_machine_is_compatible("qcom,sc8180x"))
		return -ENODEV;

	for (i = 0; i < ARRAY_SIZE(ids); i++) {
		if (cmd_db_read_slave_id(ids[i]) != CMD_DB_HW_BCM)
			return -ENODEV;
		cmds[i].addr = cmd_db_read_addr(ids[i]);
		if (!cmds[i].addr)
			return -ENODEV;
	}

	np = of_find_node_by_path("/soc@0/rsc@18200000/bcm-voter");
	if (!np)
		return -ENODEV;
	pdev = of_find_device_by_node(np);
	of_node_put(np);
	if (!pdev)
		return -ENODEV;

	dev = &pdev->dev;
	if (!dev->parent || !of_device_is_compatible(dev->of_node, "qcom,bcm-voter") ||
	    !of_device_is_compatible(dev->parent->of_node, "qcom,rpmh-rsc"))
		goto put;

	/* rpmh_read() needs its caller's parent to be the live RSC. */
	ret = -EBUSY;
	if (!device_trylock(dev->parent))
		goto put;
	if (!device_trylock(dev))
		goto unlock_parent;
	if (!dev->driver || !dev->parent->driver ||
	    !dev_get_drvdata(dev->parent))
		goto unlock;

	for (i = 0; i < ARRAY_SIZE(ids); i++) {
		ret = rpmh_read(dev, &cmds[i]);
		if (ret) {
			dev_err(dev, "SPX BCM read %s failed: %d\n", ids[i], ret);
			break;
		}
		dev_info(dev, "SPX BCM read %s addr=%#x data=%#x valid=%u x=%u y=%u\n",
			 ids[i], cmds[i].addr, cmds[i].data,
			 u32_get_bits(cmds[i].data, BCM_TCS_CMD_VALID_MASK),
			 u32_get_bits(cmds[i].data, BCM_TCS_CMD_VOTE_X_MASK),
			 u32_get_bits(cmds[i].data, BCM_TCS_CMD_VOTE_Y_MASK));
	}

unlock:
	device_unlock(dev);
unlock_parent:
	device_unlock(dev->parent);
put:
	put_device(dev);
	return ret;
}
module_init(spx_bcm_observe_init);

static void __exit spx_bcm_observe_exit(void)
{
}
module_exit(spx_bcm_observe_exit);

MODULE_DESCRIPTION("Surface Pro X one-shot read-only BCM vote snapshot");
MODULE_LICENSE("GPL");
