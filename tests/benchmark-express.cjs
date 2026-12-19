const app = require('express')();
app.disable('x-powered-by');
app.disable('etag');
app.get('/text', (req, res) => res.type('text/plain').send('Hello, World!'));
app.get('/json', (req, res) => res.json({ message: 'Hello, World!' }));
app.get('/users/:id', (req, res) => res.type('text/plain').send(req.params.id));
app.listen(38083, '127.0.0.1');
