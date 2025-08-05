// const cds = require('@sap/cds');
const xsenv = require('@sap/xsenv');
module.exports = (service) => {
    service.on('dependencies', async (req, next) => {
        let dependencies = await next();
        const services = xsenv.getServices({
            html5Host: { name: 'big-repo-repo-host' },
            // destination: { tag: 'destination' },
            portal: { tag: 'launchpad' }
        });
        console.log(services);
        dependencies.push({ xsappname: services.html5Host.uaa.xsappname });
        // dependencies.push({ xsappname: services.destination.xsappname });
        dependencies.push({ xsappname: services.portal.uaa.xsappname });
        console.log("SaaS Dependencies:", JSON.stringify(dependencies));
        return dependencies;
    });
}