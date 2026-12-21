FROM nginx:1.27-alpine

COPY index.html /usr/share/nginx/html/index.html
COPY default.conf /etc/nginx/conf.d/default.conf

USER 101:101
EXPOSE 8080

CMD ["nginx", "-g", "daemon off;"]
